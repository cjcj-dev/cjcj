package cjcj::driver

import cjcj::frontend.{GlobalOptions as FrontendGlobalOptions, InProcessBackendConfig}
import cjcj::option.CandidateEmitCHIRPhase
import std.collection.ArrayList
import std.env.{getVariable, removeVariable, setVariable}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class InProcessGateTest {
    // Each excluded option is tested against a fresh, otherwise eligible invocation.
    @TestCase
    func activationGate(): Unit {
        let key = "CJCJ_INPROCESS_BACKEND"
        let previous = getVariable(key)
        try {
            removeVariable(key)
            let base = DriverOptions()
            base.target.arch = ArchType.X86_64
            @Expect(!ShouldUseInProcessBackend(base))
            for (value in ["0", "true"]) {
                setVariable(key, value)
                @Expect(!ShouldUseInProcessBackend(base))
            }
            setVariable(key, "1")
            for (arch in [ArchType.X86_64, ArchType.AARCH64, ArchType.ARM64, ArchType.ARM32]) {
                base.target.arch = arch
                @Expect(ShouldUseInProcessBackend(base))
            }
            let exclusions: Array<(DriverOptions) -> Unit> = [
                { o => o.ltoMod = LTOMode.THIN_LTO },
                { o => o.saveTemps = true },
                { o => o.dumpIR = true; o.dumpToScreen = true },
                { o => o.target.arch = ArchType.WASM32 },
                { o => o.enIncrementalCompilation = true },
                { o => o.optArg = "-custom-opt" },
                { o => o.llcArg = "-custom-llc" },
                { o => o.enablePgoInstrGen = true },
                { o => o.enablePgoInstrUse = true },
                { o => o.enableConstObfuscation = Some(true) },
                { o => o.outputMode = OutputMode.CJO },
                { o => o.outputMode = OutputMode.CHIR },
                { o => o.emitCHIRPhase = CandidateEmitCHIRPhase.OPT },
                { o => o.target.arch = ArchType.UNKNOWN }
            ]
            for (exclude in exclusions) {
                let opts = DriverOptions()
                opts.target.arch = ArchType.X86_64
                exclude(opts)
                @Expect(!ShouldUseInProcessBackend(opts))
            }
        } finally {
            if (let Some(value) <- previous) { setVariable(key, value) } else { removeVariable(key) }
        }
    }

    @TestCase
    func objectPathsAndPublicationFollowSplitOrder(): Unit {
        let opts = FrontendGlobalOptions()
        opts.compilePackage = true
        opts.inProcessBackendConfig = Some(InProcessBackendConfig())
        opts.finalizedStreamSinglePackage = Some({ => false })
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
            let single = opts.PlanFinalizedBitcode("first", 1).getOrThrow()
            @Expect(single.size, 1)
            @Expect(FileUtil.GetFileName(single[0]), "first" + TempFileKindSuffix(TempFileKind.T_OBJ, opts))
            opts.PublishFinalizedBitcode(0, true)
            let split = opts.PlanFinalizedBitcode("second", 3).getOrThrow()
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
        }
        opts.disableBackendOpt = true
        @Expect(BuildInProcessBackendConfig(opts).passes, "default<O0>")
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
        @Expect(cfg.features, "+tagged-globals,-avx")
        @Expect(cfg.functionSections && cfg.dataSections && !cfg.useDefaultDataSections)
        @Expect(cfg.fastMathContract && cfg.verifyOut)
        @Expect(cfg.framePointer, "non-leaf")
        @Expect(cfg.relocMode, 2i32)
        @Expect(cfg.clArgs.contains("-cj-hwasan=true"))
        @Expect(cfg.clArgs.contains(opts.GetStackTraceFormat()))

        opts.target.arch = ArchType.ARM32
        opts.target.env = EnvironmentType.OHOS
        opts.optimizationLevel = OptimizationLevel.O2
        let arm = BuildInProcessBackendConfig(opts)
        @Expect(arm.triple, opts.target.GetEffectiveTripleString())
        @Expect(arm.framePointer, "all")
        @Expect(arm.clArgs.contains("--cj-stack-grow=false"))
        @Expect(arm.clArgs.contains("--cj-safepoint-outline=false"))
        opts.target.arch = ArchType.AARCH64
        opts.target.os = OSType.IOS
        @Expect(BuildInProcessBackendConfig(opts).codeModel, 1i32)
    }
}
