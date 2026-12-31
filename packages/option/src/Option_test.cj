package cjcj::option

import cjcj::utils.{FileUtil, Semaphore}
import std.unittest.*
import std.unittest.testmacro.*
import std.core.Option as CoreOption
import std.env.getVariable
import std.fs.{Directory, File, remove}
import std.collection.ArrayList

// Upstream: unittests/Option/OptionTest.cpp:18-35 (SetUp).
// cjpm has no PROJECT_SOURCE_DIR compile definition. Tests run from the repository
// root by default; standalone runners can supply that root through the environment.
private func optionTestSourceFile(): String {
    let projectPath = getVariable("PROJECT_SOURCE_DIR") ?? "."
    return FileUtil.JoinPath(projectPath, "packages/option/testdata/main.cj")
}

private func parseArgs(args: Array<String>, frontendMode!: Bool = false): (Bool, ArgList) {
    let table = CreateOptionTable(frontendMode: frontendMode)
    let argList = ArgList()
    let succ = table.ParseArgs(args, argList)
    return (succ, argList)
}

private func optionArgAt(argList: ArgList, index: Int64): CoreOption<OptionArgInstance> {
    return argList.args[index] as OptionArgInstance
}

private func inputArgAt(argList: ArgList, index: Int64): CoreOption<InputArgInstance> {
    return argList.args[index] as InputArgInstance
}

private func makeTriple(arch: ArchType, vendor: Vendor, os: OSType, env: EnvironmentType): TripleInfo {
    let info = TripleInfo()
    info.arch = arch
    info.vendor = vendor
    info.os = os
    info.env = env
    return info
}

@Test
class OptionTest {
    private var srcFile: String = ""

    private func iosLtoArgs(src: String, extra: Array<String>): Array<String> {
        let args = ArrayList<String>()
        args.add("cjc")
        args.add(all: extra)
        args.add(src)
        return args.toArray()
    }

    @BeforeEach
    func setUp(): Unit {
        srcFile = optionTestSourceFile()
    }

    @TestCase
    func repeatedCleanupPreservesCompletion(): Unit {
        let manager = TempFileManager.Instance()
        @Assert(manager.Init(GlobalOptions(), false))
        manager.DeleteTempFiles()
        manager.DeleteTempFiles()
        @Expect(manager.IsDeletionComplete())
        manager.DeleteTempFilesSignalSafe()
        @Expect(manager.IsDeletionComplete())
    }

    @TestCase
    func lastApcOccurrenceDeterminesCountAndBudget(): Unit {
        let saved = Semaphore.Get().GetCount()
        try {
            for (bareLast in [true, false]) {
                let flags = if (bareLast) { ["--jobs=4", "--apc=1", "--apc"] } else {
                    ["--jobs=4", "--apc", "--apc=1"]
                }
                let (ok, args) = parseArgs(iosLtoArgs(srcFile, flags))
                @Assert(ok)
                let opts = GlobalOptions()
                @Assert(opts.ParseFromArgs(args))
                let count = if (bareLast) { opts.jobs.value } else { 1u64 }
                @Expect(opts.aggressiveParallelCompileWithoutArg, bareLast)
                @Expect(opts.aggressiveParallelCompile.value, count)
                @Expect(Semaphore.Get().GetCount(), Int64(count + 2u64))
            }
        } finally {
            Semaphore.Get().SetCount(saved)
        }
    }

    @TestCase
    func CopyPreservesIndependentOptionState(): Unit {
        let original = GlobalOptions()
        original.optimizationLevel = OptimizationLevel.O2
        original.importPaths.add("original")
        original.environment.allVariables.add("key", "value")
        original.target.arch = ArchType.WASM32
        original.outputDir.value = "stored without a presence flag"
        original.printBCHIR[2] = true
        original.inputLibraryOrder.add(OrderedInput("lib", 3u64))
        original.frontendOutputFiles.add(TempFileInfo(fileName: "unit", isFrontendOutput: true, isPartitionOutput: true))
        original.symbolsNeedLocalizedPerPkg.add("pkg", ArrayList<String>(["symbol"]))
        original.sancovOption.traceCmp = true
        original.adaptiveUnoptimizedAPC = true

        let copy = GlobalOptions(original)
        @Expect(refEq(original.argList, copy.argList))
        @Expect(copy.optimizationLevel, OptimizationLevel.O2)
        @Expect(copy.target.arch, ArchType.WASM32)
        @Expect(copy.outputDir.hasValue, false)
        @Expect(copy.outputDir.value, "stored without a presence flag")
        @Expect(copy.printBCHIR[2])
        @Expect(copy.inputLibraryOrder[0].index, 3u64)
        @Expect(copy.frontendOutputFiles[0].isFrontendOutput)
        @Expect(copy.frontendOutputFiles[0].isPartitionOutput)
        @Expect(copy.sancovOption.traceCmp)
        @Expect(copy.adaptiveUnoptimizedAPC, true)

        copy.importPaths[0] = "changed"
        copy.environment.allVariables["key"] = "changed"
        copy.target.arch = ArchType.AARCH64
        copy.outputDir.value = "changed"
        copy.printBCHIR[2] = false
        copy.frontendOutputFiles[0] = TempFileInfo(fileName: "changed")
        copy.symbolsNeedLocalizedPerPkg["pkg"][0] = "changed"
        copy.sancovOption.traceCmp = false
        copy.adaptiveUnoptimizedAPC = false
        @Expect(original.importPaths[0], "original")
        @Expect(original.environment.allVariables["key"], "value")
        @Expect(original.adaptiveUnoptimizedAPC, true)
        @Expect(original.target.arch, ArchType.WASM32)
        @Expect(original.outputDir.value, "stored without a presence flag")
        @Expect(original.printBCHIR[2])
        @Expect(original.frontendOutputFiles[0].fileName, "unit")
        @Expect(original.symbolsNeedLocalizedPerPkg["pkg"][0], "symbol")
        @Expect(original.sancovOption.traceCmp)
    }

    @TestCase
    func ApcFrontendOutputNormalization(): Unit {
        let hardware = GetHardwareConcurrency()
        for (frontend in [false, true]) {
            for (outputPath in ["packages/option/testdata", "frontend-output.bc"]) {
                for (apc in [Array<String>(), ["--apc"], ["--apc=4"], ["--apc=1"],
                    ["--apc-split-num", "5"]]) {
                    let extra = ArrayList<String>()
                    extra.add(all: ["--output-type", "staticlib", "-j", "7", "-o", outputPath])
                    extra.add(all: apc)
                    let parsed = parseArgs(iosLtoArgs(srcFile, extra.toArray()), frontendMode: frontend)
                    @Expect(parsed[0], true)
                    let opts = GlobalOptions()
                    if (frontend) { opts.SetFrontendMode() }
                    @Expect(opts.ParseFromArgs(parsed[1]), true)
                    let requested = if (apc.isEmpty()) { 4u64 } else if (apc[0] == "--apc") {
                        7u64
                    } else if (apc[0] == "--apc=1") { 1u64 } else if (apc[0] == "--apc=4") {
                        4u64
                    } else { 5u64 }
                    let effective = if (!apc.isEmpty() && apc[0] != "--apc-split-num" && requested > hardware) {
                        hardware
                    } else {
                        requested
                    }
                    let expected = if (frontend && outputPath == "frontend-output.bc") { 1u64 } else {
                        effective
                    }
                    println("NORMALIZED frontend=${frontend} output=${outputPath} apc=${apc} value=${opts.aggressiveParallelCompile.value} expected=${expected}")
                    @Expect(opts.aggressiveParallelCompile.hasValue, true)
                    @Expect(opts.aggressiveParallelCompile.value, expected)
                }
            }
        }
    }

    @TestCase
    func DefaultOutputLengthFollowsTarget(): Unit {
        for ((target, name) in [("x86_64-unknown-linux-gnu", "main"), ("x86_64-w64-mingw32", "main.exe"),
            ("wasm32-wasi", "main.wasm"), ("wasm32-wasip2", "main.wasm"),
            ("wasm32-wasip3", "main.wasm"), ("wasm32-js", "main.wasm")]) {
            let opts = GlobalOptions()
            @Assert(ParseTargetTriple(opts, target))
            @Expect(GetDefaultOutputNameLength(target: opts.target), name.size)
        }
    }

    @TestCase
    func UnsignedOptionValuesRequireDecimalDigitsInRange(): Unit {
        @Expect(TryParseUInt64("000"), Some(0u64))
        @Expect(TryParseUInt64("18446744073709551615"), Some(UInt64.Max))
        for (invalid in ["", "+1", "-1", " 1", "1_0", "0xff", "18446744073709551616"]) {
            @Expect(TryParseUInt64(invalid).isNone())
        }
    }

    @TestCase
    func WasmTargetAliasesAndLayouts(): Unit {
        for (spelling in ["wasm32-wasi", "wasm32-wasip1", "wasm32-unknown-wasi", "wasm32-unknown-wasip1",
            "wasm32-js", "wasm32-unknown-js"]) {
            let opts = GlobalOptions()
            @Assert(ParseTargetTriple(opts, spelling))
            let js = spelling.endsWith("-js")
            let os = if (js) { "js" } else { "wasi" }
            let llvm = if (js) { "wasm32-unknown-unknown" } else { "wasm32-unknown-wasi" }
            @Expect(opts.target.OSToString(), os)
            @Expect(opts.target.GetEffectiveTripleString(), llvm)
            @Expect(opts.target.ToFullTripleString(), llvm)
            @Expect(opts.GetCangjieLibTargetPathName(), "wasm32_" + os + "_cjnative")
            @Expect(TempFileKindSuffix(TempFileKind.O_DYLIB, opts), ".wasm")
            @Expect(TempFileKindSuffix(TempFileKind.O_STATICLIB, opts), ".a")
        }
        @Expect(ParseTargetTriple(GlobalOptions(), "wasm32-apple-js"), false)
    }

    @TestCase
    func WasiP2UsesSeparateTargetAndLibraries(): Unit {
        let legacy = GlobalOptions()
        @Assert(ParseTargetTriple(legacy, "wasm32-wasip1"))
        for (name in ["wasm32-wasip2", "wasm32-unknown-wasip2"]) {
            let opts = GlobalOptions()
            @Assert(ParseTargetTriple(opts, name))
            let copy = GlobalOptions(opts)
            @Expect(copy.target.IsWasm())
            @Expect(copy.target.Equal(legacy.target), false)
            @Expect(copy.target.GetEffectiveTripleString(), "wasm32-unknown-wasip2")
            @Expect(copy.target.ToFullTripleString(), "wasm32-unknown-wasip2")
            @Expect(copy.GetCangjieLibTargetPathName(), "wasm32_wasip2_cjnative")
            @Expect(TempFileKindSuffix(TempFileKind.O_DYLIB, copy), ".wasm")
            @Expect(GetSharedLibraryExtension(copy.target.os), ".a")
        }
        for (bad in ["wasm32-apple-wasip2", "wasm32-wasip2-threads", "wasm32-wasip20"]) {
            @Expect(ParseTargetTriple(GlobalOptions(), bad), false)
        }
    }

    @TestCase
    func WasiP2ComponentOptions(): Unit {
        let flags = ["--wasm-wit", "app.wit", "--wasm-world", "app", "--wasm-adapter", "custom.wasm"]
        for (target in ["wasm32-wasip2", "wasm32-js", "wasm32-wasi"]) {
            let args = ArrayList<String>(flags)
            args.add("--target=" + target)
            let parsed = parseArgs(iosLtoArgs(srcFile, args.toArray()))
            @Assert(parsed[0])
            let opts = GlobalOptions()
            @Expect(opts.ParseFromArgs(parsed[1]), target == "wasm32-wasip2")
            if (target == "wasm32-wasip2") {
                let copy = GlobalOptions(opts)
                @Expect(copy.wasmWorld, "app")
                @Expect(copy.wasmWit, "app.wit")
                @Expect(copy.wasmAdapter, "custom.wasm")
                let serialized = copy.ToSerialized()
                @Expect(serialized.contains("wasm-wit=app.wit"))
                @Expect(serialized.contains("wasm-world=app"))
                @Expect(serialized.contains("wasm-adapter=custom.wasm"))
            }
        }
        for (flags in [["--wasm-threads"], ["--wasm-world", "app"],
            ["--output-type=staticlib", "--wasm-wit", "app.wit"], ["--cfg", "wasm32_wasip2=0"]]) {
            let args = ArrayList<String>(flags)
            args.add("--target=wasm32-wasip2")
            let parsed = parseArgs(iosLtoArgs(srcFile, args.toArray()))
            @Assert(parsed[0])
            @Expect(GlobalOptions().ParseFromArgs(parsed[1]), false)
        }
    }

    @TestCase
    func WasiP3TargetAndAsyncOption(): Unit {
        for (name in ["wasm32-wasip3", "wasm32-unknown-wasip3"]) {
            let (parsed, args) = parseArgs(["cjc", "--target=" + name, "--wasm-wit=app.wit", "--wasm-async", srcFile])
            @Assert(parsed)
            let opts = GlobalOptions()
            @Assert(opts.ParseFromArgs(args))
            let copy = GlobalOptions(opts)
            @Expect(copy.wasmAsync)
            @Expect(copy.wasmWit, "app.wit")
            @Expect(copy.target.IsWasiComponent())
            @Expect(copy.target.ToFullTripleString(), "wasm32-unknown-wasip3")
            // LLVM 23 needs a cooperative-threading libc for its wasip3 triple.
            @Expect(copy.target.GetEffectiveTripleString(), "wasm32-unknown-wasip2")
            @Expect(copy.GetCangjieLibTargetPathName(), "wasm32_wasip3_cjnative")
            @Expect(TempFileKindSuffix(TempFileKind.O_DYLIB, copy), ".wasm")
            @Expect(copy.ToSerialized().contains("wasm-async=" + BoolToSerializedString(true)))
        }
        for (bad in ["wasm32-apple-wasip3", "wasm32-wasip3-threads", "wasm32-wasip30"]) {
            @Expect(ParseTargetTriple(GlobalOptions(), bad), false)
        }
        for (flags in [["--target=wasm32-wasip2", "--wasm-async"], ["--target=wasm32-js", "--wasm-async"], ["--wasm-async"],
            ["--target=wasm32-wasip3", "--wasm-threads"], ["--target=wasm32-wasip3", "--cfg", "wasm32_wasip3=0"]]) {
            let args = ArrayList<String>(["cjc", srcFile])
            args.add(all: flags)
            let (parsed, input) = parseArgs(args.toArray())
            @Assert(parsed)
            @Expect(GlobalOptions().ParseFromArgs(input), false)
        }
    }

    @TestCase
    func WasiP2WitDirectoryOutputs(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            let wit = root + "/wit"
            @Assert(FileUtil.WriteToFile(wit + "/demo.wit", "package example:demo; world demo {}\n"))
            @Assert(FileUtil.CreateDirs(wit + "/deps/"), 0)
            @Assert(FileUtil.CreateDirs(root + "/wit2/"), 0)
            for ((path, allowed) in [("wit/demo.wit", false), ("wit/deps/new.wasm", false), ("wit2/out.wasm", true)]) {
                let (parsed, args) = parseArgs(["cjc", "--target=wasm32-wasip2", "--wasm-wit=" + wit,
                    srcFile, "-o", root + "/" + path])
                @Assert(parsed)
                @Expect(GlobalOptions().ParseFromArgs(args), allowed)
            }
        } finally {
            remove(root, recursive: true)
        }
    }

    @TestCase
    func EmptyWasmComponentOptions(): Unit {
        for (flags in [["--target=wasm32-js", "--wasm-wit="],
            ["--target=wasm32-wasip2", "--wasm-adapter="],
            ["--target=wasm32-wasip2", "--output-type=obj", "--wasm-world="]]) {
            let parsed = parseArgs(iosLtoArgs(srcFile, flags))
            @Assert(parsed[0])
            @Expect(GlobalOptions().ParseFromArgs(parsed[1]), false)
        }
    }

    @TestCase
    func WasmFeatureOptionsAndProviderAssets(): Unit {
        for (target in ["wasm32-wasi", "wasm32-js", "x86_64-unknown-linux-gnu"]) {
            for (flag in ["--wasm-threads", "--wasm-tail-call", "--wasm-relaxed-simd"]) {
                let parsed = parseArgs(iosLtoArgs(srcFile, [flag, "--target", target]))
                @Assert(parsed[0])
                let opts = GlobalOptions()
                @Expect(opts.ParseFromArgs(parsed[1]), target.startsWith("wasm"))
            }
            let parsed = parseArgs(iosLtoArgs(srcFile, ["--wasm-js-asset", "first.mjs",
                "--target", target, "--wasm-js-asset", "data/second.json"]))
            @Assert(parsed[0])
            let opts = GlobalOptions()
            @Expect(opts.ParseFromArgs(parsed[1]), target == "wasm32-js")
            if (target == "wasm32-js") {
                let serialized = GlobalOptions(opts).ToSerialized()
                @Expect(serialized[serialized.size - 2], "wasm-js-asset=first.mjs")
                @Expect(serialized[serialized.size - 1], "wasm-js-asset=data/second.json")
            }
        }
    }

    @TestCase
    func WasmFeatureCacheKeys(): Unit {
        let keys = ["wasm-jspi", "wasm-stack-switching", "wasm-wide-arithmetic", "wasm-fp16"]
        for (target in ["wasm32-wasi", "wasm32-js", "x86_64-unknown-linux-gnu"]) {
            for (key in keys) {
                let args = ArrayList<String>(["--target", target, "--" + key])
                if (key == "wasm-stack-switching") { args.add("--experimental") }
                let (ok, parsed) = parseArgs(iosLtoArgs(srcFile, args.toArray()))
                @Assert(ok)
                let opts = GlobalOptions()
                @Assert(opts.ParseFromArgs(parsed), target.startsWith("wasm"))
                if (target.startsWith("wasm")) {
                    let serialized = GlobalOptions(opts).ToSerialized()
                    for (feature in keys) {
                        @Expect(serialized.contains(feature + "=" + BoolToSerializedString(feature == key)))
                    }
                }
            }
        }
        let (ok, parsed) = parseArgs(iosLtoArgs(srcFile, ["--target", "wasm32-js", "--wasm-stack-switching"]))
        @Assert(ok)
        @Expect(GlobalOptions().ParseFromArgs(parsed), false)
    }

    @TestCase
    func ObjectCompilationIsStable(): Unit {
        for ((target, expected) in [("exe", CompileTarget.EXECUTABLE), ("staticlib", CompileTarget.STATIC_LIB),
            ("dylib", CompileTarget.SHARED_LIB)]) {
            let (parsed, args) = parseArgs(["cjc", "--output-type=obj", "--compile-target=${target}", srcFile])
            @Assert(parsed)
            let opts = GlobalOptions()
            @Assert(opts.ParseFromArgs(args))
            @Expect(opts.outputMode, OutputMode.OBJ)
            @Expect(opts.compileTarget, expected)
            @Expect(!opts.experimentalMode)
        }
    }

    @TestCase
    func ObjectOnlyLinkIsStable(): Unit {
        let dir = Directory.createTemp(".")
        try {
            let obj = dir.join("main.o")
            File.writeTo(obj, [])
            let (parsed, args) = parseArgs(["cjc", obj.toString(), "--output-type=exe"])
            @Assert(parsed)
            let opts = GlobalOptions()
            @Assert(opts.ParseFromArgs(args))
            @Expect(opts.inputObjs.size, 1)
            @Expect(!opts.experimentalMode)
        } finally {
            remove(dir, recursive: true)
        }
    }

    @TestCase
    func ObjectCompilationStillRequiresOptInForEffects(): Unit {
        let (parsed, args) = parseArgs(["cjc", "--output-type=obj", "--compile-target=exe", "--enable-eh", srcFile])
        @Assert(parsed)
        @Expect(!GlobalOptions().ParseFromArgs(args))
    }

    @TestCase
    func GlobalOptionParseFromArgsTest(): Unit {
        let parsed = parseArgs(["cjc", "--no-prelude", "--output-type", "staticlib", srcFile])
        @Expect(parsed[0], true)
        let opts = GlobalOptions()
        let succ = opts.ParseFromArgs(parsed[1])
        @Expect(succ, true)
        @Expect(opts.outputMode, OutputMode.STATIC_LIB)
    }

    @TestCase
    func JobsNormalization(): Unit {
        let hardware = GetHardwareConcurrency()
        for (target in ["x86_64-unknown-linux-gnu", "x86_64-w64-mingw32", "aarch64-apple-darwin", "aarch64-apple-ios"]) {
            for (extra in [Array<String>(), ["-j", "7"]]) {
                println("INPUT jobs target=${target} extra=${extra}")
                let args = ArrayList<String>()
                args.add(all: ["--experimental", "--target", target])
                args.add(all: extra)
                let parsed = parseArgs(iosLtoArgs(srcFile, args.toArray()))
                @Expect(parsed[0], true)
                let opts = GlobalOptions()
                @Expect(opts.ParseFromArgs(parsed[1]), true)
                let expected = if (extra.isEmpty() || 7u64 > hardware) { hardware } else { 7u64 }
                println("NORMALIZED jobs present=${opts.jobs.hasValue} value=${opts.jobs.value} expected=${expected}")
                @Expect(opts.jobs.hasValue, true)
                @Expect(opts.jobs.value, expected)
            }
        }
    }

    @TestCase
    func ApcDefaultNormalization(): Unit {
        println("INPUT default-apc -j=7")
        let parsed = parseArgs(iosLtoArgs(srcFile, ["-j", "7"]))
        @Expect(parsed[0], true)
        let opts = GlobalOptions()
        @Expect(opts.ParseFromArgs(parsed[1]), true)
        println("NORMALIZED default-apc present=${opts.aggressiveParallelCompile.hasValue} value=${opts.aggressiveParallelCompile.value}")
        @Expect(opts.aggressiveParallelCompile.hasValue, true)
        @Expect(opts.aggressiveParallelCompile.value, 4u64)
    }

    @TestCase
    func ApcOptimizedDefaultNormalization(): Unit {
        // Without an explicit APC option an optimized build (-O2 and above) is one partition; lower levels keep 4.
        for (level in ["-O0", "-O1", "-O2", "-Os", "-Oz"]) {
            println("INPUT optimized-default-apc level=${level} -j=7")
            let parsed = parseArgs(iosLtoArgs(srcFile, [level, "-j", "7"]))
            @Expect(parsed[0], true)
            let opts = GlobalOptions()
            @Expect(opts.ParseFromArgs(parsed[1]), true)
            let expected = if (level == "-O0" || level == "-O1") { 4u64 } else { 1u64 }
            println("NORMALIZED optimized-default-apc level=${level} value=${opts.aggressiveParallelCompile.value} expected=${expected}")
            @Expect(opts.aggressiveParallelCompile.hasValue, true)
            @Expect(opts.aggressiveParallelCompile.value, expected)
        }
        // An explicit option still decides at -O2. '-j' and '--apc=N' are limited to the hardware concurrency when
        // they are parsed, '--apc' alone takes the job count, and '--apc-split-num' is taken as written.
        let hardware = GetHardwareConcurrency()
        for (apc in [["--apc"], ["--apc=3"], ["--apc-split-num", "5"]]) {
            println("INPUT optimized-explicit-apc apc=${apc}")
            let extra = ArrayList<String>()
            extra.add(all: ["-O2", "-j", "7"])
            extra.add(all: apc)
            let parsed = parseArgs(iosLtoArgs(srcFile, extra.toArray()))
            @Expect(parsed[0], true)
            let opts = GlobalOptions()
            @Expect(opts.ParseFromArgs(parsed[1]), true)
            let requested = if (apc[0] == "--apc") { 7u64 } else if (apc[0] == "--apc=3") { 3u64 } else { 5u64 }
            let expected = if (apc[0] != "--apc-split-num" && requested > hardware) { hardware } else { requested }
            println("NORMALIZED optimized-explicit-apc apc=${apc} value=${opts.aggressiveParallelCompile.value} expected=${expected}")
            @Expect(opts.aggressiveParallelCompile.hasValue, true)
            @Expect(opts.aggressiveParallelCompile.value, expected)
        }
    }

    @TestCase
    func ApcSerializedForIncrementalCache(): Unit {
        // The serialized compile arguments decide whether an incremental cache is reused; they carry the partition count.
        let cases = [(["-O1"], "apc:4"), (["-O2"], "apc:1"), (["-O2", "--apc-split-num", "5"], "apc:5"),
            (["-O1", "--apc-split-num", "1"], "apc:1")]
        for ((extra, expected) in cases) {
            println("INPUT serialized-apc extra=${extra}")
            let parsed = parseArgs(iosLtoArgs(srcFile, extra))
            @Expect(parsed[0], true)
            let opts = GlobalOptions()
            @Expect(opts.ParseFromArgs(parsed[1]), true)
            let serialized = opts.ToSerialized()
            println("SERIALIZED serialized-apc extra=${extra} last=${serialized[serialized.size - 1]} expected=${expected}")
            @Expect(serialized[serialized.size - 1], expected)
        }
    }

    @TestCase
    func IncrementalO2DefaultsToMicroCGUs(): Unit {
        let base = ["--experimental", "--incremental-compile", "-O2"]
        let cases = [(Array<String>(), INCREMENTAL_MICRO_CGU_LIMIT, true), (["-j", "3"], INCREMENTAL_MICRO_CGU_LIMIT, true),
            (["--apc-split-num", "5"], 5u64, false), (["--apc-split-num", "1"], 1u64, false)]
        for ((extra, count, adaptive) in cases) {
            let args = ArrayList<String>(base)
            args.add(all: extra)
            let parsed = parseArgs(iosLtoArgs(srcFile, args.toArray()))
            @Expect(parsed[0], true)
            let opts = GlobalOptions()
            @Expect(opts.ParseFromArgs(parsed[1]), true)
            @Expect(opts.aggressiveParallelCompile.value, count)
            @Expect(opts.adaptiveIncrementalAPC, adaptive)
            // Caches written before micro-CGUs lack the marker, so they compare unequal and roll back.
            @Expect(opts.ToSerialized().contains("adaptive-incremental-apc"), adaptive)
        }
    }

    @TestCase
    func AdaptiveApcFlagEnabledOnlyForDefaultOptimizedNonIncremental(): Unit {
        let parsedO2 = parseArgs(iosLtoArgs(srcFile, ["-O2", "-j", "7"]))
        @Expect(parsedO2[0], true)
        let optsO2 = GlobalOptions()
        @Expect(optsO2.ParseFromArgs(parsedO2[1]), true)
        @Expect(optsO2.adaptiveOptimizedAPC, true)
        @Expect(optsO2.aggressiveParallelCompile.value, 1u64)

        let parsedExplicit = parseArgs(iosLtoArgs(srcFile, ["-O2", "--apc=4", "-j", "7"]))
        @Expect(parsedExplicit[0], true)
        let optsExplicit = GlobalOptions()
        @Expect(optsExplicit.ParseFromArgs(parsedExplicit[1]), true)
        @Expect(optsExplicit.adaptiveOptimizedAPC, false)

        let parsedO0 = parseArgs(iosLtoArgs(srcFile, ["-O0", "-j", "7"]))
        @Expect(parsedO0[0], true)
        let optsO0 = GlobalOptions()
        @Expect(optsO0.ParseFromArgs(parsedO0[1]), true)
        @Expect(optsO0.adaptiveOptimizedAPC, false)

        let parsedInc = parseArgs(iosLtoArgs(srcFile, ["--experimental", "-O2", "--incremental-compile", "-j", "7"]))
        @Expect(parsedInc[0], true)
        let optsInc = GlobalOptions()
        @Expect(optsInc.ParseFromArgs(parsedInc[1]), true)
        @Expect(optsInc.adaptiveOptimizedAPC, false)
        @Expect(optsInc.adaptiveUnoptimizedAPC, false)
    }

    @TestCase
    func AdaptiveUnoptimizedApcFlagGuardsAndDefaults(): Unit {
        let projectPath = getVariable("PROJECT_SOURCE_DIR") ?? "."
        let pkgDir = FileUtil.JoinPath(projectPath, "packages/option/testdata")
        for (level in ["-O0", "-O1"]) {
            let parsedFile = parseArgs(iosLtoArgs(srcFile, [level, "-j", "7"]))
            @Assert(parsedFile[0], true)
            let optsFile = GlobalOptions()
            @Assert(optsFile.ParseFromArgs(parsedFile[1]), true)
            @Expect(optsFile.adaptiveUnoptimizedAPC, true)
            @Expect(optsFile.adaptiveOptimizedAPC, false)
            @Expect(optsFile.aggressiveParallelCompile.value, 4u64)

            let parsedPkg = parseArgs(["cjc", "-p", pkgDir, level, "-j", "7"])
            @Assert(parsedPkg[0], true)
            let optsPkg = GlobalOptions()
            @Assert(optsPkg.ParseFromArgs(parsedPkg[1]), true)
            @Expect(optsPkg.adaptiveUnoptimizedAPC, true)
            let fixed = GlobalOptions(optsPkg)
            fixed.adaptiveUnoptimizedAPC = false
            @Expect(fixed.ToSerialized() == optsPkg.ToSerialized(), false)
            @Expect(optsPkg.adaptiveOptimizedAPC, false)
            @Expect(optsPkg.limitDefaultAPCForSmallPackages, false)
            @Expect(optsPkg.aggressiveParallelCompile.value, 4u64)
        }

        // Explicit APC / split-num options must always take precedence over adaptive low-opt splitting.
        for (apc in [["--apc"], ["--apc=1"], ["--apc=3"], ["--apc-split-num", "5"]]) {
            let extra = ArrayList<String>(["-O0", "-j", "7"])
            extra.add(all: apc)
            let parsed = parseArgs(iosLtoArgs(srcFile, extra.toArray()))
            @Assert(parsed[0], true)
            let opts = GlobalOptions()
            @Assert(opts.ParseFromArgs(parsed[1]), true)
            @Expect(opts.adaptiveUnoptimizedAPC, false)
            @Expect(opts.adaptiveOptimizedAPC, false)
        }

        // Incremental compilation, coverage, frontendMode, and Wasm stay non-adaptive at -O0.
        let parsedInc = parseArgs(iosLtoArgs(srcFile, ["--experimental", "-O0", "--incremental-compile", "-j", "7"]))
        @Assert(parsedInc[0], true)
        let optsInc = GlobalOptions()
        @Assert(optsInc.ParseFromArgs(parsedInc[1]), true)
        @Expect(optsInc.adaptiveUnoptimizedAPC, false)
        @Expect(optsInc.aggressiveParallelCompile.value, 4u64)

        let parsedCov = parseArgs(iosLtoArgs(srcFile, ["-O0", "--coverage", "-j", "7"]))
        @Assert(parsedCov[0], true)
        let optsCov = GlobalOptions()
        @Assert(optsCov.ParseFromArgs(parsedCov[1]), true)
        @Expect(optsCov.adaptiveUnoptimizedAPC, false)
        @Expect(optsCov.aggressiveParallelCompile.value, 1u64)

        let parsedFe = parseArgs(iosLtoArgs(srcFile, ["-O0", "-j", "7", "-o", pkgDir]), frontendMode: true)
        @Assert(parsedFe[0], true)
        let optsFe = GlobalOptions()
        optsFe.SetFrontendMode()
        @Assert(optsFe.ParseFromArgs(parsedFe[1]), true)
        @Expect(optsFe.adaptiveUnoptimizedAPC, false)

        for (target in ["wasm32-wasi", "wasm32-js"]) {
            let parsedWasm = parseArgs(iosLtoArgs(srcFile, ["--target", target, "-O0", "-j", "7"]))
            @Assert(parsedWasm[0], true)
            let optsWasm = GlobalOptions()
            @Assert(optsWasm.ParseFromArgs(parsedWasm[1]), true)
            @Expect(optsWasm.adaptiveUnoptimizedAPC, false)
            @Expect(optsWasm.adaptiveOptimizedAPC, false)
        }

        // Windows --output-type=obj hits needsUnsupportedObjPartialLink and must stay single-module.
        let parsedWinObj = parseArgs(iosLtoArgs(srcFile,
            ["--target", "x86_64-w64-mingw32", "--output-type=obj", "-O0", "-j", "7"]))
        @Assert(parsedWinObj[0], true)
        let optsWinObj = GlobalOptions()
        @Assert(optsWinObj.ParseFromArgs(parsedWinObj[1]), true)
        @Expect(optsWinObj.aggressiveParallelCompile.value, 1u64)
        @Expect(optsWinObj.adaptiveUnoptimizedAPC, false)
        @Expect(optsWinObj.adaptiveOptimizedAPC, false)
    }

    @TestCase
    func ApcPlatformNormalization(): Unit {
        let hardware = GetHardwareConcurrency()
        for (target in ["x86_64-unknown-linux-gnu", "x86_64-w64-mingw32", "aarch64-apple-darwin", "aarch64-apple-ios"]) {
            for (apc in [Array<String>(), ["--apc"], ["--apc=3"], ["--apc-split-num", "5"]]) {
                println("INPUT platform target=${target} apc=${apc}")
                let extra = ArrayList<String>()
                extra.add(all: ["--experimental", "--target", target, "-j", "7"])
                extra.add(all: apc)
                let parsed = parseArgs(iosLtoArgs(srcFile, extra.toArray()))
                @Expect(parsed[0], true)
                let opts = GlobalOptions()
                @Expect(opts.ParseFromArgs(parsed[1]), true)
                let requested = if (apc.isEmpty()) { 4u64 } else if (apc[0] == "--apc") {
                    7u64
                } else if (apc[0] == "--apc=3") { 3u64 } else { 5u64 }
                let clamped = if (!apc.isEmpty() && apc[0] != "--apc-split-num" && requested > hardware) {
                    hardware
                } else {
                    requested
                }
                let expected = clamped
                println("NORMALIZED target=${target} apc=${apc} present=${opts.aggressiveParallelCompile.hasValue} value=${opts.aggressiveParallelCompile.value} expected=${expected}")
                @Expect(opts.aggressiveParallelCompile.hasValue, true)
                @Expect(opts.aggressiveParallelCompile.value, expected)
            }
        }
    }

    @TestCase
    func WasmObjectOutputUsesOnePartition(): Unit {
        // Partitions would need llvm-objcopy localization, which does not support Wasm objects.
        for (target in ["wasm32-wasi", "wasm32-js"]) {
            for (apc in [Array<String>(), ["--apc"], ["--apc=3"], ["--apc-split-num", "5"]]) {
                let extra = ArrayList<String>()
                extra.add(all: ["--target", target, "--output-type=obj", "-O0", "-j", "7"])
                extra.add(all: apc)
                let parsed = parseArgs(iosLtoArgs(srcFile, extra.toArray()))
                @Assert(parsed[0], true)
                let opts = GlobalOptions()
                @Assert(opts.ParseFromArgs(parsed[1]), true)
                @Expect(opts.aggressiveParallelCompile.hasValue, true)
                @Expect(opts.aggressiveParallelCompile.value, 1u64)
                @Expect(opts.adaptiveOptimizedAPC, false)
                @Expect(opts.adaptiveUnoptimizedAPC, false)
            }
        }
    }

    @TestCase
    func ApcUniversalPlatformAndObjModeNormalization(): Unit {
        let hardware = GetHardwareConcurrency()
        let makeHostOpts = { hostOS: OSType =>
            let opts = GlobalOptions()
            opts.host.os = hostOS
            if (hostOS == OSType.DARWIN) {
                opts.host.arch = ArchType.AARCH64
                opts.host.vendor = Vendor.APPLE
                opts.host.env = EnvironmentType.NOT_AVAILABLE
            } else {
                opts.host.arch = ArchType.X86_64
                opts.host.vendor = Vendor.UNKNOWN
                opts.host.env = EnvironmentType.GNU
            }
            return opts
        }
        // Multi-object outputs (exe/staticlib/dylib) support APC across ALL native & cross targets.
        for (hostOS in [OSType.LINUX, OSType.DARWIN, OSType.WINDOWS]) {
            for (target in ["x86_64-unknown-linux-gnu", "x86_64-w64-mingw32",
                "aarch64-apple-darwin", "aarch64-apple-ios"]) {
                for (level in ["-O0", "-O1", "-O2", "-Os", "-Oz"]) {
                    let parsed = parseArgs(iosLtoArgs(srcFile,
                        ["--experimental", "--target", target, level, "-j", "7"]))
                    @Assert(parsed[0])
                    let opts = makeHostOpts(hostOS)
                    @Assert(opts.ParseFromArgs(parsed[1]))
                    let lowOpt = level == "-O0" || level == "-O1"
                    @Expect(opts.aggressiveParallelCompile.hasValue, true)
                    @Expect(opts.aggressiveParallelCompile.value, if (lowOpt) { 4u64 } else { 1u64 })
                    @Expect(opts.adaptiveOptimizedAPC, !lowOpt)
                }
                for (apc in [["--apc"], ["--apc=3"], ["--apc=1"], ["--apc-split-num", "5"]]) {
                    let extra = ArrayList<String>(["--experimental", "--target", target, "-O2", "-j", "7"])
                    extra.add(all: apc)
                    let parsed = parseArgs(iosLtoArgs(srcFile, extra.toArray()))
                    @Assert(parsed[0])
                    let opts = makeHostOpts(hostOS)
                    @Assert(opts.ParseFromArgs(parsed[1]))
                    let requested = if (apc[0] == "--apc") {
                        7u64
                    } else if (apc[0] == "--apc=3") {
                        3u64
                    } else if (apc[0] == "--apc=1") {
                        1u64
                    } else {
                        5u64
                    }
                    let expected = if (apc[0] != "--apc-split-num" && requested > hardware) {
                        hardware
                    } else {
                        requested
                    }
                    @Expect(opts.aggressiveParallelCompile.value, expected)
                    @Expect(opts.adaptiveOptimizedAPC, false)
                }
            }
        }
        // Single-object `--output-type=obj` supports APC only where a relocatable `ld -r` exists:
        // Linux on any host, and Darwin/iOS on a Darwin host; Windows and cross-Darwin clamp to 1.
        for (hostOS in [OSType.LINUX, OSType.DARWIN]) {
            for (target in ["x86_64-unknown-linux-gnu", "x86_64-w64-mingw32",
                "aarch64-apple-darwin", "aarch64-apple-ios"]) {
                let parsed = parseArgs(iosLtoArgs(srcFile,
                    ["--experimental", "--target", target, "--output-type=obj", "-O0", "-j", "7"]))
                @Assert(parsed[0])
                let opts = makeHostOpts(hostOS)
                @Assert(opts.ParseFromArgs(parsed[1]))
                let objApcSupported = target == "x86_64-unknown-linux-gnu" ||
                    (hostOS == OSType.DARWIN &&
                        (target == "aarch64-apple-darwin" || target == "aarch64-apple-ios"))
                @Expect(opts.aggressiveParallelCompile.value, if (objApcSupported) { 4u64 } else { 1u64 })
            }
        }
    }

    @TestCase
    func ApcLtoNormalization(): Unit {
        for (target in ["x86_64-unknown-linux-gnu", "x86_64-w64-mingw32", "aarch64-apple-darwin", "aarch64-apple-ios"]) {
            for (apc in [Array<String>(), ["--apc"], ["--apc=3"], ["--apc-split-num", "5"]]) {
                println("INPUT lto target=${target} apc=${apc}")
                let extra = ArrayList<String>()
                extra.add(all: ["--experimental", "--target", target,
                    "--lto", "full", "--output-type", "dylib", "-j", "7"])
                extra.add(all: apc)
                let parsed = parseArgs(iosLtoArgs(srcFile, extra.toArray()))
                @Expect(parsed[0], true)
                let opts = GlobalOptions()
                let success = opts.ParseFromArgs(parsed[1])
                let supported = target == "x86_64-unknown-linux-gnu" || target == "aarch64-apple-ios"
                println("NORMALIZED lto target=${target} success=${success} present=${opts.aggressiveParallelCompile.hasValue}")
                @Expect(success, supported)
                if (!supported) { continue }
                println("NORMALIZED lto target=${target} value=${opts.aggressiveParallelCompile.value}")
                @Expect(opts.aggressiveParallelCompile.value, 1u64)
            }
        }
    }

    @TestCase
    func ApcCoverageNormalization(): Unit {
        for (target in ["x86_64-unknown-linux-gnu", "x86_64-w64-mingw32", "aarch64-apple-darwin", "aarch64-apple-ios"]) {
            for (apc in [Array<String>(), ["--apc"], ["--apc=3"], ["--apc-split-num", "5"]]) {
                println("INPUT coverage target=${target} apc=${apc}")
                let extra = ArrayList<String>()
                extra.add(all: ["--experimental", "--target", target, "--coverage", "-j", "7"])
                extra.add(all: apc)
                let parsed = parseArgs(iosLtoArgs(srcFile, extra.toArray()))
                @Expect(parsed[0], true)
                let opts = GlobalOptions()
                @Expect(opts.ParseFromArgs(parsed[1]), true)
                println("NORMALIZED coverage target=${target} value=${opts.aggressiveParallelCompile.value}")
                @Expect(opts.aggressiveParallelCompile.value, 1u64)
            }
        }
    }

    @TestCase
    func PgoOptionsTest01(): Unit {
        let parsed = parseArgs(["cjc", "--pgo-instr-gen=cj.profraw", srcFile])
        @Expect(parsed[0], true)
        let opts = GlobalOptions()
        let succ = opts.ParseFromArgs(parsed[1])
        @Expect(succ, true)
        @Expect(opts.pgoProfileFile, "cj.profraw")
    }

    @TestCase
    func PgoNativeAliasesTest(): Unit {
        for (flag in ["--pgo-gen=run.profraw", "--fprofile-generate=run.profraw"]) {
            let parsed = parseArgs(["cjc", flag, srcFile])
            @Expect(parsed[0], true)
            let opts = GlobalOptions()
            @Expect(opts.ParseFromArgs(parsed[1]), true)
            @Expect(opts.enablePgoInstrGen, true)
            @Expect(opts.pgoProfileFile, "run.profraw")
        }
        let parsed = parseArgs(["cjc", "--pgo-use", "merged.profdata", srcFile])
        @Expect(parsed[0], true)
        let opts = GlobalOptions()
        @Expect(opts.ParseFromArgs(parsed[1]), false)
        @Expect(opts.enablePgoInstrUse, true)
        @Expect(opts.pgoProfileFile, "merged.profdata")
    }

    @TestCase
    func PgoGenerationRejectedForWasm(): Unit {
        for (flag in ["--pgo-gen=run.profraw", "--pgo-instr-gen=run.profraw",
            "--fprofile-generate=run.profraw"]) {
            let parsed = parseArgs(["cjc", "--target=wasm32-wasi", flag, srcFile])
            @Expect(parsed[0], true)
            let opts = GlobalOptions()
            @Expect(opts.ParseFromArgs(parsed[1]), false)
        }
    }

    @TestCase
    func PgoOptionsTest02(): Unit {
        let parsed = parseArgs(["cjc", "--pgo-instr-gen", "--target=aarch64-linux-ohos"])
        @Expect(parsed[0], true)
        let opts = GlobalOptions()
        let succ = opts.ParseFromArgs(parsed[1])
        @Expect(succ, false)
    }

    // PORT-DEFERRED: NoArgsTest constructs cangjie::Driver and calls ExecuteCompilation; packages/option does not depend on packages/driver.

    @TestCase
    func InvalidArgsTest(): Unit {
        let parsed = parseArgs(["cjc", "--no-prelude", "c"])
        @Expect(parsed[0], true)
        let opts = GlobalOptions()
        let succ = opts.ParseFromArgs(parsed[1])
        @Expect(succ, false)
    }

    @TestCase
    func StackTraceFormatTest(): Unit {
        let parsedDefault = parseArgs(["cjc"])
        @Expect(parsedDefault[0], true)
        let defaultOpts = GlobalOptions()
        defaultOpts.ParseFromArgs(parsedDefault[1])
        @Expect(defaultOpts.stackTraceFmt, StackTraceFormat.DEFAULT)

        let parsedNamedDefault = parseArgs(["cjc", "--stack-trace-format", "default"])
        @Expect(parsedNamedDefault[0], true)
        let namedDefaultOpts = GlobalOptions()
        namedDefaultOpts.ParseFromArgs(parsedNamedDefault[1])
        @Expect(namedDefaultOpts.stackTraceFmt, StackTraceFormat.DEFAULT)

        let parsedSimple = parseArgs(["cjc", "--stack-trace-format", "simple"])
        @Expect(parsedSimple[0], true)
        let simpleOpts = GlobalOptions()
        simpleOpts.ParseFromArgs(parsedSimple[1])
        @Expect(simpleOpts.stackTraceFmt, StackTraceFormat.SIMPLE)

        let parsedAll = parseArgs(["cjc", "--stack-trace-format", "all"])
        @Expect(parsedAll[0], true)
        let allOpts = GlobalOptions()
        allOpts.ParseFromArgs(parsedAll[1])
        @Expect(allOpts.stackTraceFmt, StackTraceFormat.ALL)

        let parsedMissing = parseArgs(["cjc", "--stack-trace-format"])
        @Expect(parsedMissing[0], false)
    }

    @TestCase
    func EmptyModuleNameTest(): Unit {
        let parsed = parseArgs(["cjc", "--module-name"])
        @Expect(parsed[0], false)
    }


}

@Test
class IsPossibleMatchingTripleNameTest {
    @TestCase
    func VaildTripleName1(): Unit {
        let info = makeTriple(ArchType.X86_64, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.GNU)
        @Expect(IsPossibleMatchingTripleName(info, "x86_64-pc-linux-gnu"), true)
    }

    @TestCase
    func VaildTripleName2(): Unit {
        let info = makeTriple(ArchType.X86_64, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.GNU)
        @Expect(IsPossibleMatchingTripleName(info, "x86_64-unknown-linux-gnu"), true)
    }

    @TestCase
    func VaildTripleName3(): Unit {
        let info = makeTriple(ArchType.X86_64, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.GNU)
        @Expect(IsPossibleMatchingTripleName(info, "x86_64-linux-gnu"), true)
    }

    @TestCase
    func InvaildTripleName1(): Unit {
        let info = makeTriple(ArchType.X86_64, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.GNU)
        @Expect(IsPossibleMatchingTripleName(info, "aarch64-linux-gnu"), false)
    }

    @TestCase
    func InvaildTripleName2(): Unit {
        let info = makeTriple(ArchType.X86_64, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.GNU)
        @Expect(IsPossibleMatchingTripleName(info, "notatriplename"), false)
    }
}

@Test
class ToFullTripleStringTest {
    @TestCase
    func ArchNameTest(): Unit {
        let cases = [
            (makeTriple(ArchType.X86_64, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.GNU), "x86_64-unknown-linux-gnu"),
            (makeTriple(ArchType.AARCH64, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.GNU), "aarch64-unknown-linux-gnu"),
            (makeTriple(ArchType.UNKNOWN, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.GNU), "unknown-unknown-linux-gnu")
        ]
        for (item in cases) {
            @Expect(item[0].ToFullTripleString(), item[1])
        }
    }

    @TestCase
    func VendorNameTest(): Unit {
        let cases = [
            (makeTriple(ArchType.X86_64, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.GNU), "x86_64-unknown-linux-gnu"),
            (makeTriple(ArchType.X86_64, Vendor.PC, OSType.UNKNOWN, EnvironmentType.NOT_AVAILABLE), "x86_64-pc-unknown")
        ]
        for (item in cases) {
            @Expect(item[0].ToFullTripleString(), item[1])
        }
    }

    @TestCase
    func OSNameTest(): Unit {
        let info = makeTriple(ArchType.X86_64, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.GNU)
        @Expect(info.ToFullTripleString(), "x86_64-unknown-linux-gnu")
    }

    @TestCase
    func EnvironmentNameTest(): Unit {
        let cases = [
            (makeTriple(ArchType.X86_64, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.GNU), "x86_64-unknown-linux-gnu"),
            (makeTriple(ArchType.X86_64, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.OHOS), "x86_64-unknown-linux-ohos")
        ]
        for (item in cases) {
            @Expect(item[0].ToFullTripleString(), item[1])
        }
    }
}

@Test
class OptionTableTest {
    private var srcFile: String = ""

    @BeforeEach
    func setUp(): Unit {
        srcFile = optionTestSourceFile()
    }

    @TestCase
    func ParseArgsTestEmptyInput(): Unit {
        let table = CreateOptionTable()
        let argList = ArgList()
        table.ParseArgs([], argList)
    }

    @TestCase
    func ParseArgsTestEmptyArg(): Unit {
        let parsed = parseArgs(["cjc", ""])
        @Expect(parsed[0], true)
    }

    @TestCase
    func ParseArgsTestSpaceArg(): Unit {
        let parsed = parseArgs(["cjc", " "])
        @Expect(parsed[0], true)
    }

    @TestCase
    func ParseArgsTestDashOnlyArg(): Unit {
        let parsed = parseArgs(["cjc", "-"])
        @Expect(parsed[0], false)
    }

    @TestCase
    func ParseArgsTestSeparatedError(): Unit {
        let parsed = parseArgs(["cjc", "-o"])
        @Expect(parsed[0], false)
    }

    @TestCase
    func ParseArgsTestSeparatedCorrect(): Unit {
        let parsed = parseArgs(["cjc", "-o", "a.out"])
        @Expect(parsed[0], true)
    }

    @TestCase
    func ParseArgsTestFlagError(): Unit {
        let parsed = parseArgs(["cjc", "-not-exist-arg"])
        @Expect(parsed[0], false)
    }

    @TestCase
    func ParseArgsRejectsInternalFrontendFlag(): Unit {
        let parsed = parseArgs(["cjc-frontend", "--typecheck", "main.cj"], frontendMode: true)
        @Expect(parsed[0], false)
    }

    @TestCase
    func ParseArgsTestFlagCorrect(): Unit {
        let parsed = parseArgs(["cjc", "-v"])
        @Expect(parsed[0], true)
    }

    @TestCase
    func ParseArgsTestJoinedError(): Unit {
        let parsed = parseArgs(["cjc", "-not-exist-arg=local"])
        @Expect(parsed[0], false)
    }

    @TestCase
    func ParseArgsTestJoinedCorrect(): Unit {
        let parsed = parseArgs(["cjc", "--output-type=staticlib"])
        @Expect(parsed[0], true)
    }

    @TestCase
    func CommonCliFlagSpellings(): Unit {
        let parsed = parseArgs(["cjc", "-O0", "-O2", "-o", "product", "--output-type=staticlib",
            "--target", "x86_64-unknown-linux-gnu", "-Llib", "-l", "math", "--import-path", "modules", "-p", "src"])
        @Assert(parsed[0])
        let args = parsed[1].optionArgs
        let expected = [
            (ID.OPTIMIZATION_0, "-O0", "", false),
            (ID.OPTIMIZATION_2, "-O2", "", false),
            (ID.OUTPUT_FILE, "-o", "product", false),
            (ID.OUTPUT_TYPE, "--output-type", "staticlib", true),
            (ID.TARGET, "--target", "x86_64-unknown-linux-gnu", false),
            (ID.LIBRARY_PATH, "-L", "lib", false),
            (ID.LIBRARY, "-l", "math", false),
            (ID.IMPORT_PATH, "--import-path", "modules", false),
            (ID.PACKAGE_COMPILE, "-p", "", false)
        ]
        @Assert(args.size, expected.size)
        for (index in 0..expected.size) {
            let (id, name, value, joined) = expected[index]
            @Expect(args[index].info.id, id)
            @Expect(args[index].name, name)
            @Expect(args[index].value, value)
            @Expect(args[index].hasJoinedValue, joined)
        }
        @Assert(parsed[1].inputArgs.size, 1)
        @Expect(parsed[1].inputArgs[0].value, "src")
    }

    @TestCase
    func HelpAliasesAndInvalidArguments(): Unit {
        for (spelling in ["--help", "-h"]) {
            let parsed = parseArgs(["cjc", spelling])
            @Assert(parsed[0])
            let options = GlobalOptions()
            @Assert(options.ParseFromArgs(parsed[1]))
            @Expect(options.showUsage)
            @Expect(parsed[1].optionArgs[0].info.help, "Show usage")
        }
        @Expect(parseArgs(["cjc", "--not-a-cjc-option"])[0], false)
        @Expect(parseArgs(["cjc", "--output-type=invalid"])[0], false)
        @Expect(parseArgs(["cjc", "--output-type", "invalid"])[0], false)
        @Expect(parseArgs(["cjc", "-o"])[0], false)
        @Expect(parseArgs(["cjc-frontend", "-Llib"], frontendMode: true)[0], false)
    }

    @TestCase
    func ParsedMetadataRemainsVisibleInTable(): Unit {
        let table = CreateOptionTable()
        let output = table.ParseOptionArg("-oproduct").getOrThrow().info
        let optimization = table.ParseOptionArg("-O2").getOrThrow().info
        let originalBackend = output.backends[0]
        output.backends[0] = Backend.UNKNOWN
        @Expect(table.ParseOptionArg("-oproduct").isNone())
        output.backends[0] = originalBackend

        var sawOutput = false
        var sawOptimization = false
        for (info in table.optionInfos) {
            if (info.id == ID.OUTPUT_FILE) { sawOutput = refEq(info, output) }
            if (info.id == ID.OPTIMIZATION_2) { sawOptimization = refEq(info, optimization) }
        }
        @Expect(sawOutput)
        @Expect(sawOptimization)
        @Expect(refEq(output, table.ParseOptionArg("--output=product").getOrThrow().info))
    }

    @TestCase
    func ParseArgsTestCorrect1(): Unit {
        let parsed = parseArgs(["cjc-frontend", "--dump-ir", "main.cj", "test.cj"], frontendMode: true)
        @Expect(parsed[0], true)
        let argList = parsed[1]
        @Expect(argList.args.size, 3)
        if (let Some(arg) <- optionArgAt(argList, 0)) {
            @Expect(arg.info.GetID(), ID.DUMP_IR)
        } else {
            @Expect(false, true)
        }
        if (let Some(input1) <- inputArgAt(argList, 1)) {
            @Expect(input1.value, "main.cj")
        } else {
            @Expect(false, true)
        }
        if (let Some(input2) <- inputArgAt(argList, 2)) {
            @Expect(input2.value, "test.cj")
        } else {
            @Expect(false, true)
        }
    }

    @TestCase
    func ParseArgsTestCorrect2(): Unit {
        let parsed = parseArgs(["cjc-frontend", "-Woff", "all", "main.cj"], frontendMode: true)
        @Expect(parsed[0], true)
        let argList = parsed[1]
        @Expect(argList.args.size, 2)
        if (let Some(arg) <- optionArgAt(argList, 0)) {
            @Expect(arg.info.GetID(), ID.WARN_OFF)
            @Expect(arg.value, "all")
        } else {
            @Expect(false, true)
        }
    }

    @TestCase
    func ArgListTest(): Unit {
        let parsed = parseArgs(["cjc", "-Woff", "all", "main.cj"])
        let argList = parsed[1]
        @Expect(argList.args.size, 2)
        if (let Some(arg) <- optionArgAt(argList, 0)) {
            @Expect(arg.info.GetID(), ID.WARN_OFF)
            @Expect(arg.value, "all")
        } else {
            @Expect(false, true)
        }
    }

    private func ensureIosLtoSrc(): String {
        let path = "/tmp/ios_lto_gate_main.cj"
        let wrote = FileUtil.WriteToFile(path, "main(): Int64 { return 0 }\n")
        if (wrote) {
            return path
        }
        return srcFile
    }

    private func runIosLto(name: String, args: Array<String>): Bool {
        eprintln("IOS_LTO_BEGIN " + name)
        let parsed = parseArgs(args)
        if (!parsed[0]) {
            eprintln("IOS_LTO_END " + name + " rc=false")
            return false
        }
        let opts = GlobalOptions()
        let succ = opts.ParseFromArgs(parsed[1])
        let rcText = if (succ) { "true" } else { "false" }
        eprintln("IOS_LTO_END " + name + " rc=" + rcText)
        return succ
    }

    private func iosLtoArgs(src: String, extra: Array<String>): Array<String> {
        let args = Array<String>(1 + extra.size + 1, repeat: "")
        args[0] = "cjc"
        var i: Int64 = 0
        while (i < extra.size) {
            args[i + 1] = extra[i]
            i = i + 1
        }
        args[extra.size + 1] = src
        return args
    }

    @TestCase
    func IosDylibLtoExperimental(): Unit {
        let src = ensureIosLtoSrc()
        let succ = runIosLto("IosDylibLtoExperimental", iosLtoArgs(src, [
            "--experimental", "--lto", "full", "--output-type", "dylib", "--target", "aarch64-apple-ios"
        ]))
        println("EXECUTED IosDylibLtoExperimental rc=" + if (succ) { "true" } else { "false" })
        @Expect(succ, true)
    }

    @TestCase
    func IosStaticlibLtoExperimental(): Unit {
        let src = ensureIosLtoSrc()
        let succ = runIosLto("IosStaticlibLtoExperimental", iosLtoArgs(src, [
            "--experimental", "--lto", "full", "--output-type", "staticlib", "--target", "aarch64-apple-ios"
        ]))
        println("EXECUTED IosStaticlibLtoExperimental rc=" + if (succ) { "true" } else { "false" })
        @Expect(succ, true)
    }

    @TestCase
    func IosDylibLtoNoExperimental(): Unit {
        let src = ensureIosLtoSrc()
        let succ = runIosLto("IosDylibLtoNoExperimental", iosLtoArgs(src, [
            "--lto", "full", "--output-type", "dylib", "--target", "aarch64-apple-ios"
        ]))
        println("EXECUTED IosDylibLtoNoExperimental rc=" + if (succ) { "true" } else { "false" })
        @Expect(succ, false)
    }

    @TestCase
    func DarwinLtoRejected(): Unit {
        let src = ensureIosLtoSrc()
        let succ = runIosLto("DarwinLtoRejected", iosLtoArgs(src, [
            "--lto", "full", "--target", "aarch64-apple-darwin"
        ]))
        println("EXECUTED DarwinLtoRejected rc=" + if (succ) { "true" } else { "false" })
        @Expect(succ, false)
    }

    @TestCase
    func WindowsLtoRejected(): Unit {
        let src = ensureIosLtoSrc()
        let succ = runIosLto("WindowsLtoRejected", iosLtoArgs(src, [
            "--lto", "full", "--target", "x86_64-w64-mingw32"
        ]))
        println("EXECUTED WindowsLtoRejected rc=" + if (succ) { "true" } else { "false" })
        @Expect(succ, false)
    }

    @TestCase
    func LinuxExeVisibilityWarns(): Unit {
        let src = ensureIosLtoSrc()
        let succ = runIosLto("LinuxExeVisibilityWarns", iosLtoArgs(src, [
            "--lto", "full", "--lto-keep-pkg-visibility", "mypkg", "--output-type", "exe",
            "--target", "x86_64-unknown-linux-gnu"
        ]))
        println("EXECUTED LinuxExeVisibilityWarns rc=" + if (succ) { "true" } else { "false" })
        @Expect(succ, true)
    }

    @TestCase
    func LinuxDylibVisibilitySilent(): Unit {
        let src = ensureIosLtoSrc()
        let succ = runIosLto("LinuxDylibVisibilitySilent", iosLtoArgs(src, [
            "--lto", "full", "--lto-keep-pkg-visibility", "mypkg", "--output-type", "dylib",
            "--target", "x86_64-unknown-linux-gnu"
        ]))
        println("EXECUTED LinuxDylibVisibilitySilent rc=" + if (succ) { "true" } else { "false" })
        @Expect(succ, true)
    }

    @TestCase
    func IosStaticlibVisibilitySilent(): Unit {
        let src = ensureIosLtoSrc()
        let succ = runIosLto("IosStaticlibVisibilitySilent", iosLtoArgs(src, [
            "--experimental", "--lto", "full", "--lto-keep-pkg-visibility", "mypkg",
            "--output-type", "staticlib", "--target", "aarch64-apple-ios"
        ]))
        println("EXECUTED IosStaticlibVisibilitySilent rc=" + if (succ) { "true" } else { "false" })
        @Expect(succ, true)
    }

    @TestCase
    func IosVisibilityAnyOutputMode(): Unit {
        let src = ensureIosLtoSrc()
        let exe = runIosLto("IosVisibilityExe", iosLtoArgs(src, [
            "--experimental", "--lto", "full", "--lto-keep-pkg-visibility", "mypkg",
            "--output-type", "exe", "--target", "aarch64-apple-ios"
        ]))
        let dylib = runIosLto("IosVisibilityDylib", iosLtoArgs(src, [
            "--experimental", "--lto", "full", "--lto-keep-pkg-visibility", "mypkg",
            "--output-type", "dylib", "--target", "aarch64-apple-ios"
        ]))
        println("EXECUTED IosVisibilityAnyOutputMode exe=" + if (exe) { "true" } else { "false" } +
            " dylib=" + if (dylib) { "true" } else { "false" })
    }

    private func localModeCfgOff(opts: GlobalOptions): Bool {
        for ((key, value) in opts.passedWhenKeyValue) {
            if (key == "local_mode_api" && value == "off") { return true }
        }
        return false
    }

    private func runLocalMode(name: String, target: String, extra: Array<String>, opts: GlobalOptions): Bool {
        eprintln("LOCAL_MODE_BEGIN " + name)
        let args = ArrayList<String>()
        args.add("cjc")
        args.add("--experimental")
        args.add("--enable-local-mode")
        args.add("--cfg")
        args.add("local_mode_api=off")
        args.add("--output-type")
        args.add("staticlib")
        args.add("--target")
        args.add(target)
        args.add(all: extra)
        args.add(srcFile)
        let parsed = parseArgs(args.toArray())
        if (!parsed[0]) {
            eprintln("LOCAL_MODE_END " + name + " rc=false stage=parse")
            return false
        }
        let succ = opts.ParseFromArgs(parsed[1])
        let rcText = if (succ) { "true" } else { "false" }
        eprintln("LOCAL_MODE_END " + name + " rc=" + rcText)
        return succ
    }

    @TestCase
    func LocalModeCrossTargetAccepted(): Unit {
        let targets = ["wasm32-wasi", "aarch64-linux-android", "x86_64-w64-mingw32", "aarch64-apple-darwin",
            "aarch64-unknown-linux-ohos", "x86_64-unknown-linux-gnu"]
        for (target in targets) {
            let opts = GlobalOptions()
            let succ = runLocalMode("LocalModeCrossTargetAccepted " + target, target, Array<String>(), opts)
            println("EXECUTED LocalModeCrossTargetAccepted target=" + target + " rc=" + if (succ) { "true" } else { "false" })
            @Expect(succ, true)
            @Expect(opts.enableLocalMode, true)
            @Expect(localModeCfgOff(opts), true)
        }
    }

    @TestCase
    func LocalModeIllegalComboRejected(): Unit {
        let host = "x86_64-unknown-linux-gnu"
        let incremental = runLocalMode("LocalModeIncremental", host, ["--incremental-compile"], GlobalOptions())
        println("EXECUTED LocalModeIncremental rc=" + if (incremental) { "true" } else { "false" })
        @Expect(incremental, false)
        let emitChir = runLocalMode("LocalModeEmitChir", host, ["--emit-chir=raw"], GlobalOptions())
        println("EXECUTED LocalModeEmitChir rc=" + if (emitChir) { "true" } else { "false" })
        @Expect(emitChir, false)
        let chirPath = "/tmp/local_mode_common_part.chir"
        let wrote = FileUtil.WriteToFile(chirPath, "common\n")
        @Expect(wrote, true)
        let commonChir = runLocalMode("LocalModeCommonChir", host, ["--common-part-chir", chirPath], GlobalOptions())
        println("EXECUTED LocalModeCommonChir rc=" + if (commonChir) { "true" } else { "false" })
        @Expect(commonChir, false)
        let interpreterOpts = GlobalOptions()
        interpreterOpts.interpreter = true
        let interpreter = runLocalMode("LocalModeInterpreter", host, Array<String>(), interpreterOpts)
        println("EXECUTED LocalModeInterpreter rc=" + if (interpreter) { "true" } else { "false" })
        @Expect(interpreter, false)
        let cjdOpts = GlobalOptions()
        cjdOpts.compileCjd = true
        let cjd = runLocalMode("LocalModeCompileCjd", host, Array<String>(), cjdOpts)
        println("EXECUTED LocalModeCompileCjd rc=" + if (cjd) { "true" } else { "false" })
        @Expect(cjd, false)
        let backendOpts = GlobalOptions()
        backendOpts.backend = BackendType.UNKNOWN
        let backend = runLocalMode("LocalModeNonCjnative", host, Array<String>(), backendOpts)
        println("EXECUTED LocalModeNonCjnative rc=" + if (backend) { "true" } else { "false" })
        @Expect(backend, false)
    }

    @TestCase
    func LocalModeIllegalComboControl(): Unit {
        let host = "x86_64-unknown-linux-gnu"
        let plain = runLocalMode("LocalModePlainHost", host, Array<String>(), GlobalOptions())
        println("EXECUTED LocalModePlainHost rc=" + if (plain) { "true" } else { "false" })
        @Expect(plain, true)
        let args = ArrayList<String>()
        args.add("cjc")
        args.add("--experimental")
        args.add("--incremental-compile")
        args.add("--output-type")
        args.add("staticlib")
        args.add("--target")
        args.add(host)
        args.add(srcFile)
        let parsed = parseArgs(args.toArray())
        @Expect(parsed[0], true)
        let opts = GlobalOptions()
        let withoutLocal = opts.ParseFromArgs(parsed[1])
        println("EXECUTED LocalModeIncrementalWithoutFlag rc=" + if (withoutLocal) { "true" } else { "false" })
        @Expect(withoutLocal, true)
        @Expect(opts.enIncrementalCompilation, true)
        @Expect(opts.enableLocalMode, false)
    }

    private func runLocalModeApi(name: String, target: String, api: String, opts: GlobalOptions): Bool {
        eprintln("LOCAL_MODE_BEGIN " + name)
        let args = ArrayList<String>()
        args.add("cjc")
        args.add("--experimental")
        args.add("--enable-local-mode")
        args.add("--cfg")
        args.add("local_mode_api=" + api)
        args.add("--output-type")
        args.add("staticlib")
        args.add("--target")
        args.add(target)
        args.add(srcFile)
        let parsed = parseArgs(args.toArray())
        if (!parsed[0]) {
            eprintln("LOCAL_MODE_END " + name + " rc=false stage=parse")
            return false
        }
        let succ = opts.ParseFromArgs(parsed[1])
        let rcText = if (succ) { "true" } else { "false" }
        eprintln("LOCAL_MODE_END " + name + " rc=" + rcText)
        return succ
    }

    @TestCase
    func LocalModeApiOnRejectedOnWasm(): Unit {
        for (target in ["wasm32-wasi", "wasm32-js"]) {
            let opts = GlobalOptions()
            let succ = runLocalModeApi("LocalModeApiOn " + target, target, "on", opts)
            println("EXECUTED LocalModeApiOn target=" + target + " rc=" + if (succ) { "true" } else { "false" })
            @Expect(succ, false)
            @Expect(opts.enableLocalMode, true)
            @Expect(opts.SupportsLocalModeLowering(), false)
            // Only the API request is rejected, so the lowering gate is what failed above.
            let off = GlobalOptions()
            @Expect(runLocalModeApi("LocalModeApiOff " + target, target, "off", off), true)
            @Expect(off.SupportsLocalModeLowering(), false)
        }
    }

    @TestCase
    func LocalModeApiOnAcceptedOnNativeTargets(): Unit {
        let targets = ["x86_64-unknown-linux-gnu", "aarch64-unknown-linux-gnu", "aarch64-apple-darwin",
            "x86_64-apple-darwin", "x86_64-w64-mingw32", "aarch64-linux-android", "aarch64-unknown-linux-ohos"]
        for (target in targets) {
            let opts = GlobalOptions()
            let succ = runLocalModeApi("LocalModeApiOn " + target, target, "on", opts)
            println("EXECUTED LocalModeApiOn target=" + target + " rc=" + if (succ) { "true" } else { "false" })
            @Expect(succ, true)
            @Expect(opts.enableLocalMode, true)
            @Expect(opts.SupportsLocalModeLowering(), true)
        }
    }

    @TestCase
    func LocalModeLoweringTargetMatrix(): Unit {
        let targets = [
            ("x86_64-unknown-linux-gnu", true), ("aarch64-unknown-linux-gnu", true),
            ("aarch64-apple-darwin", true), ("x86_64-apple-darwin", true), ("x86_64-w64-mingw32", true),
            ("aarch64-linux-android", true), ("aarch64-unknown-linux-ohos", true), ("aarch64-apple-ios", true),
            ("wasm32-wasi", false), ("wasm32-wasip1", false), ("wasm32-js", false)]
        for ((target, supported) in targets) {
            let opts = GlobalOptions()
            @Assert(ParseTargetTriple(opts, target))
            println("EXECUTED LocalModeLoweringTargetMatrix target=" + target)
            @Expect(opts.SupportsLocalModeLowering(), supported)
        }
    }

    @TestCase
    func FlagOccurrenceSetTest(): Unit {
        let optionTable = CreateOptionTable()
        for (info in optionTable.optionInfos) {
            if (info.GetKind() == Kind.FLAG) {
                @Expect(info.GetOccurrenceType(), Occurrence.MULTIPLE_OCCURRENCE)
            }
        }
    }

    @TestCase
    func SectionAndGcSectionFlagsVisibleAndParsed(): Unit {
        let src = optionTestSourceFile()
        // Linux ELF defaults to function/data sections and gc-sections enabled for non-debug builds.
        let defOpts = GlobalOptions()
        let parsedDef = parseArgs(["--target=x86_64-unknown-linux-gnu", src])
        @Assert(parsedDef[0], true)
        @Expect(defOpts.ParseFromArgs(parsedDef[1]), true)
        @Expect(defOpts.enableFuncSections, true)
        @Expect(defOpts.enableDataSections, true)
        @Expect(defOpts.enableGcSections, true)

        // -g keeps function/data sections for later links but disables default gc-sections.
        let dbgOpts = GlobalOptions()
        let parsedDbg = parseArgs(["--target=x86_64-unknown-linux-gnu", "-g", src])
        @Assert(parsedDbg[0], true)
        @Expect(dbgOpts.ParseFromArgs(parsedDbg[1]), true)
        @Expect(dbgOpts.enableFuncSections, true)
        @Expect(dbgOpts.enableDataSections, true)
        @Expect(dbgOpts.enableGcSections, false)

        // Coverage and sanitizer/sancov builds keep section defaults off so unreferenced instrumentation sections stay intact.
        let covOpts = GlobalOptions()
        let parsedCov = parseArgs(["--target=x86_64-unknown-linux-gnu", "--coverage", src])
        @Assert(parsedCov[0], true)
        @Expect(covOpts.ParseFromArgs(parsedCov[1]), true)
        @Expect(covOpts.enableFuncSections, false)
        @Expect(covOpts.enableDataSections, false)
        @Expect(covOpts.enableGcSections, false)

        let sanHome = Directory.createTemp(".").toString()
        try {
            let asanDir = FileUtil.JoinPath(sanHome, "runtime/lib/linux_x86_64_cjnative/asan")
            Directory.create(asanDir, recursive: true)
            File.writeTo(FileUtil.JoinPath(asanDir, "libcangjie-runtime.so"), Array<Byte>())
            let sanOpts = GlobalOptions()
            sanOpts.cangjieHome = sanHome
            sanOpts.sanitizerType = SanitizerType.ADDRESS
            let parsedSan = parseArgs(["--target=x86_64-unknown-linux-gnu", src])
            @Assert(parsedSan[0], true)
            @Expect(sanOpts.ParseFromArgs(parsedSan[1]), true)
            @Expect(sanOpts.enableFuncSections, false)
            @Expect(sanOpts.enableDataSections, false)
            @Expect(sanOpts.enableGcSections, false)
        } finally {
            remove(sanHome, recursive: true)
        }

        let sancovOpts = GlobalOptions()
        let parsedSancov = parseArgs(["--target=x86_64-unknown-linux-gnu", "--sanitizer-coverage-trace-pc-guard", src])
        @Assert(parsedSancov[0], true)
        @Expect(sancovOpts.ParseFromArgs(parsedSancov[1]), true)
        @Expect(sancovOpts.enableFuncSections, false)
        @Expect(sancovOpts.enableDataSections, false)
        @Expect(sancovOpts.enableGcSections, false)

        // Explicit enable flags override false defaults (e.g. -g or non-Linux target).
        let onOpts = GlobalOptions()
        let parsedOn = parseArgs(["--target=x86_64-unknown-linux-gnu", "-g",
            "--ffunction-sections", "--fdata-sections", "--gc-sections", src])
        @Assert(parsedOn[0], true)
        @Expect(onOpts.ParseFromArgs(parsedOn[1]), true)
        @Expect(onOpts.enableFuncSections, true)
        @Expect(onOpts.enableDataSections, true)
        @Expect(onOpts.enableGcSections, true)

        // Explicit disable flags override true defaults on Linux ELF.
        let offOpts = GlobalOptions()
        let parsedOff = parseArgs(["--target=x86_64-unknown-linux-gnu", "--fno-function-sections",
            "--fno-data-sections", "--no-gc-sections", src])
        @Assert(parsedOff[0], true)
        @Expect(offOpts.ParseFromArgs(parsedOff[1]), true)
        @Expect(offOpts.enableFuncSections, false)
        @Expect(offOpts.enableDataSections, false)
        @Expect(offOpts.enableGcSections, false)

        // Windows MinGW defaults to function-sections and gc-sections, keeping data-sections off by default
        // (COFF lacks ELF KEEP(*(.cjmetadata.*)) and -data-sections turns CJMetadata globals into discardable COMDATs).
        let winOpts = GlobalOptions()
        let parsedWin = parseArgs(["cjc", "--target=x86_64-w64-mingw32", src])
        @Assert(parsedWin[0], true)
        @Expect(winOpts.ParseFromArgs(parsedWin[1]), true)
        @Expect(winOpts.enableFuncSections, true)
        @Expect(winOpts.enableDataSections, false)
        @Expect(winOpts.enableGcSections, true)

        let winDbgOpts = GlobalOptions()
        let parsedWinDbg = parseArgs(["cjc", "--target=x86_64-w64-mingw32", "-g", src])
        @Assert(parsedWinDbg[0], true)
        @Expect(winDbgOpts.ParseFromArgs(parsedWinDbg[1]), true)
        @Expect(winDbgOpts.enableFuncSections, true)
        @Expect(winDbgOpts.enableDataSections, false)
        @Expect(winDbgOpts.enableGcSections, false)

        let winOffOpts = GlobalOptions()
        let parsedWinOff = parseArgs(["cjc", "--target=x86_64-w64-mingw32", "--fno-function-sections",
            "--no-gc-sections", "--fdata-sections", src])
        @Assert(parsedWinOff[0], true)
        @Expect(winOffOpts.ParseFromArgs(parsedWinOff[1]), true)
        @Expect(winOffOpts.enableFuncSections, false)
        @Expect(winOffOpts.enableDataSections, true)
        @Expect(winOffOpts.enableGcSections, false)

        // Darwin keeps section/dead-strip defaults off until Cjstart.S protects __CJMETAHEADER,__cjmetaheader
        // with no_dead_strip, while honoring explicit --gc-sections.
        let macOpts = GlobalOptions()
        let parsedMac = parseArgs(["cjc", "--target=aarch64-apple-darwin", src])
        @Assert(parsedMac[0], true)
        @Expect(macOpts.ParseFromArgs(parsedMac[1]), true)
        @Expect(macOpts.enableFuncSections, false)
        @Expect(macOpts.enableDataSections, false)
        @Expect(macOpts.enableGcSections, false)

        let macExplicitGc = GlobalOptions()
        let parsedMacGc = parseArgs(["cjc", "--target=aarch64-apple-darwin", "--gc-sections", src])
        @Assert(parsedMacGc[0], true)
        @Expect(macExplicitGc.ParseFromArgs(parsedMacGc[1]), true)
        @Expect(macExplicitGc.enableGcSections, true)
    }

    @TestCase
    func CjoOutputAcceptedAcrossTargets(): Unit {
        let src = optionTestSourceFile()
        let outDir = Directory.createTemp(".").toString()
        try {
            let targets = [
                "x86_64-unknown-linux-gnu",
                "aarch64-unknown-linux-gnu",
                "aarch64-apple-darwin",
                "x86_64-apple-darwin",
                "x86_64-w64-mingw32",
                "aarch64-linux-android",
                "aarch64-unknown-linux-ohos",
                "wasm32-wasi"
            ]
            for (target in targets) {
                let opts = GlobalOptions()
                let parsed = parseArgs(["cjc", "--experimental", "--target=" + target,
                    "--output-type=cjo", "-o", outDir, src])
                @Assert(parsed[0], true)
                @Expect(opts.ParseFromArgs(parsed[1]), true)
                @Expect(opts.outputMode, OutputMode.CJO)
            }
            // Non-directory output and incremental compilation remain rejected across targets.
            let badOut = GlobalOptions()
            let parsedBadOut = parseArgs(["cjc", "--experimental", "--target=aarch64-apple-darwin",
                "--output-type=cjo", "-o", src, src])
            @Assert(parsedBadOut[0], true)
            @Expect(badOut.ParseFromArgs(parsedBadOut[1]), false)

            let badInc = GlobalOptions()
            let parsedBadInc = parseArgs(["cjc", "--experimental", "--target=x86_64-w64-mingw32",
                "--output-type=cjo", "--incremental-compile", "-o", outDir, src])
            @Assert(parsedBadInc[0], true)
            @Expect(badInc.ParseFromArgs(parsedBadInc[1]), false)
        } finally {
            remove(outDir, recursive: true)
        }
    }

    @TestCase
    func BackendConfigMirrorsWasmCrossAndCoverageOptions(): Unit {
        let baseFeatures = "+bulk-memory,+sign-ext,+nontrapping-fptoint,+mutable-globals,+simd128," +
            "-multivalue,+reference-types,+extended-const,+exception-handling"
        let wasm = GlobalOptions()
        @Assert(ParseTargetTriple(wasm, "wasm32-wasi"))
        let wasmCfg = InProcessBackendConfig(wasm, "")
        @Expect(wasmCfg.triple, "wasm32-unknown-wasi")
        @Expect(wasmCfg.relocMode, 1i32)
        @Expect(wasmCfg.features, baseFeatures)

        wasm.wasmThreads = true
        wasm.wasmTailCall = true
        wasm.wasmRelaxedSimd = true
        @Expect(InProcessBackendConfig(wasm, "").features, baseFeatures + ",+atomics,+tail-call,+relaxed-simd")

        let cross = GlobalOptions()
        cross.host = makeTriple(ArchType.X86_64, Vendor.UNKNOWN, OSType.LINUX, EnvironmentType.GNU)
        cross.target = makeTriple(ArchType.AARCH64, Vendor.APPLE, OSType.IOS, EnvironmentType.NOT_AVAILABLE)
        cross.enableCoverage = true
        let crossCfg = InProcessBackendConfig(cross, "")
        @Expect(crossCfg.triple, "aarch64-apple-ios")
        @Expect(crossCfg.codeModel, 1i32)
        @Expect(crossCfg.relocMode, 2i32)
        @Expect(crossCfg.passes, "default<O0>,insert-gcov-profiling")
    }

    @TestCase
    func TargetFeaturesOptionParsingValidationAndBackendConfigMerge(): Unit {
        // Stable visible driver option: accepted without --experimental in driver mode, rejected by cjc-frontend.
        let (feOk, _) = parseArgs(["cjc-frontend", "--target-features=+avx2", srcFile], frontendMode: true)
        @Expect(feOk, false)

        let (okJoined, joinedList) = parseArgs(["cjc", "--target-features=+avx2,-avx512f", srcFile])
        @Assert(okJoined, true)
        let info = optionArgAt(joinedList, 0).getOrThrow().info
        @Expect(info.GetID() == ID.TARGET_FEATURES, true)
        @Expect(info.GetKind() == Kind.SEPARATED, true)
        @Expect(info.BelongsToBackend(Backend.CJNATIVE), true)
        @Expect(info.BelongsGroup(Group.DRIVER), true)
        @Expect(info.BelongsGroup(Group.STABLE), true)
        @Expect(info.BelongsGroup(Group.VISIBLE), true)
        @Expect(info.help,
            "Enable or disable target CPU features (comma-separated LLVM +feat/-feat list, e.g. +avx2,-avx512f)")

        let optsJoined = GlobalOptions()
        @Assert(optsJoined.ParseFromArgs(joinedList), true)
        @Expect(optsJoined.targetFeatures, Some("+avx2,-avx512f"))
        @Expect(GlobalOptions(optsJoined).targetFeatures, Some("+avx2,-avx512f"))
        @Expect(optsJoined.ToSerialized().contains("target-features=+avx2,-avx512f"), true)
        @Expect(GlobalOptions().ToSerialized().any({ s => s.startsWith("target-features=") }), false)

        // Separated form and multiple occurrences append in CLI order so later flags override earlier ones.
        let (okMulti, multiList) = parseArgs([
            "cjc", "--target-features", "+avx2,+bmi2", "--target-features=-avx512_bf16,+armv8.2-a", srcFile
        ])
        @Assert(okMulti, true)
        let optsMulti = GlobalOptions()
        @Assert(optsMulti.ParseFromArgs(multiList), true)
        @Expect(optsMulti.targetFeatures, Some("+avx2,+bmi2,-avx512_bf16,+armv8.2-a"))

        // Validation rejects empty strings, empty comma items, missing +/-, bare +/-, and invalid feature names.
        for (bad in ["", ",", "avx2", "+avx2,bmi2", "+avx2,,+bmi2", "+avx2,", ",+avx2",
            "+", "-", "+avx2,-", "++avx2", "--avx2", "+-avx2", "+avx2 -bmi2", " +avx2", "+avx2=1"]) {
            @Expect(ValidateTargetFeatures(bad).isSome(), true)
            let (p1, list1) = parseArgs(["cjc", "--target-features=" + bad, srcFile])
            @Assert(p1, true)
            @Expect(GlobalOptions().ParseFromArgs(list1), false)
            let (p2, list2) = parseArgs(["cjc", "--target-features", bad, srcFile])
            @Assert(p2, true)
            @Expect(GlobalOptions().ParseFromArgs(list2), false)
        }

        // Merging order in BackendConfig: target defaults first (Wasm, HwAsan), user --target-features last.
        let hwasan = GlobalOptions()
        hwasan.target.arch = ArchType.AARCH64
        hwasan.sanitizerType = SanitizerType.HWADDRESS
        hwasan.targetFeatures = Some("+lse,-mte")
        @Expect(InProcessBackendConfig(hwasan, "").features, "+tagged-globals,+lse,-mte")

        let wasmBase = "+bulk-memory,+sign-ext,+nontrapping-fptoint,+mutable-globals,+simd128," +
            "-multivalue,+reference-types,+extended-const,+exception-handling"
        let wasm = GlobalOptions()
        @Assert(ParseTargetTriple(wasm, "wasm32-wasi"), true)
        wasm.wasmWideArithmetic = true
        wasm.wasmFp16 = true
        wasm.targetFeatures = Some("+tail-call,-simd128")
        @Expect(InProcessBackendConfig(wasm, "").features,
            wasmBase + ",+wide-arithmetic,+fp16,+tail-call,-simd128")
    }

    @TestCase
    func FrontendOptionsPreserveJoinedFlagsAndEndOfOptions(): Unit {
        let opts = GlobalOptions()
        @Assert(CreateOptionTable().ParseArgs(["cjc", "--time-trace=t.json", "--emit-chir=raw",
            "--plugin-arg", "p:opt=x=y", "--", "plain.cj", "-input.cj"], opts.argList))
        opts.frontendOutputFiles.add(TempFileInfo(filePath: "out.bc"))
        @Expect(opts.GenerateFrontendOptions(), ["--time-trace=t.json", "--emit-chir=raw",
            "--plugin-arg", "p:opt=x=y", "-o", "out.bc", "--", "plain.cj", "-input.cj"])
    }

    @TestCase
    func TargetTripleValidationAndIosCacheKey(): Unit {
        let ios11 = GlobalOptions()
        @Assert(ParseTargetTriple(ios11, "arm64-apple-ios11"), true)
        let ios17 = GlobalOptions()
        @Assert(ParseTargetTriple(ios17, "arm64-apple-ios17"), true)
        @Expect(ios11.target.ToFullTripleString() != ios17.target.ToFullTripleString(), true)
        @Expect(ios11.ToSerialized()[1] != ios17.ToSerialized()[1], true)

        for (bad in [
            "x86_64-linux-mingw32",
            "x86_64-darwin-android23",
            "aarch64-unknown-darwin-android",
            "aarch64-linux-android22",
            "aarch64-linux-androidjunk31",
            "aarch64-linux-androidjunk",
            "x86_64-apple-darwin-junk",
            "arm64-apple-iosjunk",
            "arm64-apple-ios17."
        ]) {
            @Expect(ParseTargetTriple(GlobalOptions(), bad), false)
        }

        // Switching target clears stale apiLevel from a previous target.
        let opts = GlobalOptions()
        @Assert(ParseTargetTriple(opts, "aarch64-linux-android31"), true)
        @Expect(opts.target.apiLevel, "31")
        @Assert(ParseTargetTriple(opts, "x86_64-linux-gnu"), true)
        @Expect(opts.target.apiLevel, "")
    }

    @TestCase
    func TieredCGUBackendConfigSelectsLightweightPipelinesForMetadataAndColdGlue(): Unit {
        let hosted = GlobalOptions()
        hosted.optimizationLevel = OptimizationLevel.O2
        let base = InProcessBackendConfig(hosted, "")
        @Expect(base.passes, "default<O2>")
        @Expect(base.cgOptLevel, 2i32)

        let hot = ResolveTieredBackendConfig(base, CGUOptTier.Hot, hosted)
        @Expect(hot.passes, "default<O2>")
        @Expect(hot.cgOptLevel, 2i32)

        let meta = ResolveTieredBackendConfig(base, CGUOptTier.MetadataOnly, hosted)
        @Expect(meta.passes, "cangjie-o0")
        @Expect(meta.cgOptLevel, 0i32)

        let cold = ResolveTieredBackendConfig(base, CGUOptTier.ColdGlue, hosted)
        @Expect(cold.passes, "function(sroa,early-cse,simplifycfg,dce),cangjie-o0")
        @Expect(cold.cgOptLevel, 0i32)

        // Freestanding native and wasm use minimal vanilla LLVM pipelines without Cangjie GC passes.
        let fs = GlobalOptions()
        fs.freestanding = true
        fs.optimizationLevel = OptimizationLevel.O3
        let fsBase = InProcessBackendConfig(fs, "")
        let fsMeta = ResolveTieredBackendConfig(fsBase, CGUOptTier.MetadataOnly, fs)
        let fsCold = ResolveTieredBackendConfig(fsBase, CGUOptTier.ColdGlue, fs)
        @Expect(fsMeta.passes, "module(default<O0>)")
        @Expect(fsMeta.cgOptLevel, 0i32)
        @Expect(fsCold.passes, "always-inline,function(sroa,early-cse,simplifycfg,dce)")
        @Expect(fsCold.cgOptLevel, 0i32)

        // Coverage / sanitizers / Os / PGO disable tier downgrades fail-closed.
        let cov = GlobalOptions()
        cov.optimizationLevel = OptimizationLevel.O2
        cov.enableCoverage = true
        let covBase = InProcessBackendConfig(cov, "")
        @Expect(ResolveTieredBackendConfig(covBase, CGUOptTier.MetadataOnly, cov).passes, covBase.passes)

        let oz = GlobalOptions()
        oz.optimizationLevel = OptimizationLevel.Oz
        let ozBase = InProcessBackendConfig(oz, "")
        @Expect(ResolveTieredBackendConfig(ozBase, CGUOptTier.ColdGlue, oz).passes, ozBase.passes)

        @Expect(CGUOptTierWeight(CGUOptTier.Hot, OptimizationLevel.O3), 4)
        @Expect(CGUOptTierWeight(CGUOptTier.Hot, OptimizationLevel.O2), 3)
        @Expect(CGUOptTierWeight(CGUOptTier.ColdGlue, OptimizationLevel.O3), 1)
        @Expect(CGUOptTierWeight(CGUOptTier.MetadataOnly, OptimizationLevel.O2), 1)
    }

    // PORT-DEFERRED: DISABLED_OccurrenceTestExistTest checks the C++ tree's LLT filesystem layout and is disabled upstream.

    @TestCase
    func nonPackageCacheNameKeepsFileBoundaries(): Unit {
        func cacheName(files: Array<String>): String {
            let options = GlobalOptions()
            options.compilePackage = false
            options.srcFiles.add(all: files)
            return options.GenerateNamesOfCachedDirAndFile("p").file
        }
        // Both lists concatenate to `a.cjb.cjc.cj`.
        @Expect(cacheName(["a.cj", "b.cjc.cj"]) != cacheName(["a.cjb.cj", "c.cj"]), true)
        @Expect(cacheName(["ab"]) != cacheName(["a", "b"]), true)
        // The name does not depend on the order of the inputs.
        @Expect(cacheName(["b.cj", "a.cj"]), cacheName(["a.cj", "b.cj"]))
    }
}
