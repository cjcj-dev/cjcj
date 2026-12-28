package cjc

import cjcj::driver.{Driver, DriverFrontendOptions, HostTripleInfo}
@When[os == "Linux"]
import cjcj::driver.StringifyEnvironment
@When[os == "Linux"]
import cjcj::frontend.SourceManager
@When[os == "Linux"]
import cjcj::macro_pkg.RuntimeInit
@When[os == "Linux"]
import std.collection.HashMap
@When[os == "Linux"]
import std.env.{getCommand, getVariables}
@When[os == "Linux"]
import std.process.executeWithOutput
import cjcj::frontend.{CompileStage, CompilerInvocation, DiagnosticEngine, WithCodeGenBackend}
import cjcj::frontend_tool.DefaultCompilerInstance
import cjcj::option.{MaybeUInt64, OptimizationLevel, OutputMode, TempFileInfo, TempFileManager}
import std.collection.ArrayList
import std.env.{getVariable, removeVariable, setVariable}
import std.fs.{Directory, File, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

// Observe the actual split count passed by EmitPackageIR to the driver.
private class FailingBackendOptions <: DriverFrontendOptions {
    let prepared = ArrayList<Int64>()

    init(driver: Driver, attempts: ArrayList<Array<String>>) {
        super(driver, initBackend: { argv =>
            attempts.add(argv)
            (false, "forced initialization failure")
        })
    }

    public override func PrepareFinalizedBitcode(total: Int64): Unit {
        prepared.add(total)
        super.PrepareFinalizedBitcode(total)
    }
}

private func WithEmissionFixture(forceBackend: Bool, run: (String, String) -> Unit): Unit {
    WithCodeGenBackend<Unit>(Some(LLVMCodeGenBackend()), { =>
        let key = "CJCJ_INPROCESS_BACKEND"
        let previous = getVariable(key)
        let root = Directory.createTemp(".").toString()
        try {
            if (forceBackend) { setVariable(key, "1") } else { removeVariable(key) }
            run(root, getVariable("CANGJIE_HOME").getOrThrow())
        } finally {
            if (let Some(value) <- previous) { setVariable(key, value) } else { removeVariable(key) }
            let _ = removeIfExists(root, recursive: true)
        }
    })
}

private func CheckFailedEmission(driver: Driver, expectedModules: Int64): Unit {
    let attempts = ArrayList<Array<String>>()
    let options = FailingBackendOptions(driver, attempts)
    options.SetCompilationCachedPath()
    let invocation = CompilerInvocation()
    invocation.globalOptions = options
    let manager = TempFileManager.Instance()
    try {
        @Assert(manager.Init(options, false))
        try (instance = DefaultCompilerInstance(invocation, driver.diag)) {
            @Assert(instance.Compile(stage: CompileStage.CHIR))
            @Expect(!instance.CodegenOnePackage(false))
            @Expect(options.prepared.toArray(), [expectedModules])
            @Expect(options.FinalizedStreamFailed())
            @Expect(options.GetInProcessBackendConfig().isNone())
            @Expect(options.frontendOutputFiles.size, 0)
            @Assert(attempts.size, 1)
            // Only process-wide LLVM flags belong here. The pipeline travels in cfg.passes.
            @Expect(attempts[0][0], "cjc")
            @Expect(attempts[0].contains(driver.driverOptions.GetStackTraceFormat()))
            @Expect(!attempts[0].contains("--cangjie-pipeline"))
            options.PrepareFinalizedBitcode(expectedModules)
            @Expect(attempts.size, 1)
        }
    } finally {
        manager.DeleteTempFiles()
    }
}

@Test
class InProcessEmissionTest {
    @TestCase
    func preparationFailureAbortsFinalizedBitcodeStream(): Unit {
        WithEmissionFixture(true, { root, sdk =>
            let input = root + "/probe.cj"
            File.writeTo(input, """
                package probe
                public func first(x: Int64): Int64 { x + 1 }
                public func second(x: Int64): Int64 { x * 2 }
                """.toArray())
            try (diag = DiagnosticEngine()) {
                let driver = Driver(Array<String>(), diag, executableName: sdk + "/bin/cjc")
                let opts = driver.driverOptions
                opts.host = HostTripleInfo()
                opts.target = HostTripleInfo()
                opts.cangjieHome = sdk
                opts.srcFiles.add(input)
                opts.output = root + "/result.a"
                opts.outputMode = OutputMode.STATIC_LIB
                opts.optimizationLevel = OptimizationLevel.O2
                opts.jobs = MaybeUInt64(2u64)
                opts.aggressiveParallelCompile = MaybeUInt64(2u64)
                CheckFailedEmission(driver, 2)
            }
        })
    }
}

@When[os == "Linux"]
@Test
class SingleSourceEmissionTest {
    @TestCase
    func singleSourceUsesActualSplitCountAtLowOptimization(): Unit {
        WithEmissionFixture(false, { root, sdk =>
            let input = root + "/hello.cj"
            // Give the splitter enough bodies for four modules in a small package.
            File.writeTo(input, """
                public func first(): Int64 { 1 }
                public func second(): Int64 { 2 }
                public func third(): Int64 { 3 }
                public func fourth(): Int64 { 4 }
                main() { println(first() + second() + third() + fourth()) }
                """.toArray())
            for (level in ["-O0", "-O1"]) {
                for (explicitApc in [false, true]) {
                    let args = ["cjc", level, "-j", "2", input, "-o", root + "/hello"]
                    let command = if (explicitApc) { args.concat(["--apc-split-num", "4"]) } else { args }
                    try (diag = DiagnosticEngine()) {
                        let driver = Driver(command, diag, executableName: sdk + "/bin/cjc")
                        driver.EnvironmentSetup(StringifyEnvironment())
                        @Assert(driver.ParseArgs())
                        CheckFailedEmission(driver, if (explicitApc) { 4 } else { 1 })
                    }
                }
            }
        })
    }
}

@When[os == "Linux"]
@Test
class InProcessProgramTest {
    // LLVM parses backend flags once per process. Isolate each compiler configuration.
    private func RunInChild(name: String, run: (String, String) -> Unit): Unit {
        let key = "CJCJ_TEST_INPROCESS_PROGRAM"
        if (getVariable(key) == Some(name)) {
            // The library and its consumer share one process-wide macro runtime.
            try {
                WithEmissionFixture(false, run)
            } finally {
                RuntimeInit.GetInstance().CloseRuntime()
            }
            return
        }
        let env = HashMap<String, String>(getVariables())
        env[key] = name
        let (rc, out, err) = executeWithOutput(getCommand(),
            ["--filter=InProcessProgramTest." + name, "--no-color", "--no-progress", "--show-all-output"],
            environment: env)
        if (rc != 0) { println(String.fromUtf8(out) + String.fromUtf8(err)) }
        @Assert(rc, 0)
        @Assert(String.fromUtf8(out).contains(name))
    }

    private func Compile(sdk: String, args: Array<String>): Unit {
        try (diag = DiagnosticEngine()) {
            diag.SetSourceManager(SourceManager())
            // Bootstrap SDKs predating --runtime-abi export only the C entry points.
            // Match build-compiler.mjs stage 2 when linking these programs against one.
            let (rc, help, _) = executeWithOutput(sdk + "/bin/cjc", ["--help"])
            @Assert(rc, 0)
            let abi = if (String.fromUtf8(help).contains("--runtime-abi")) {
                Array<String>()
            } else { ["--runtime-abi=legacy-c"] }
            let driver = Driver(["cjc", "-j", "2"].concat(abi).concat(args), diag, executableName: sdk + "/bin/cjc")
            driver.EnvironmentSetup(StringifyEnvironment())
            @Assert(driver.ParseArgs())
            @Assert(driver.ExecuteCompilation())
            // An external LLVM invocation would have received bitcode from the frontend.
            let outputs = driver.driverOptions.frontendOutputFiles
            @Assert(!outputs.isEmpty())
            for (file in outputs) { @Expect(file.filePath.endsWith(".o")) }
        } finally {
            TempFileManager.Instance().DeleteTempFiles()
        }
    }

    private func CheckOutput(program: String, expected: String): Unit {
        let (rc, out, err) = executeWithOutput(program, [])
        if (rc != 0) { println(String.fromUtf8(err)) }
        @Assert(rc, 0)
        @Expect(String.fromUtf8(out).trimAscii(), expected)
    }

    @TestCase
    func debugExecutablePreservesDwarf(): Unit {
        RunInChild("debugExecutablePreservesDwarf", { root, sdk =>
            let source = root + "/debug.cj"
            let program = root + "/debug"
            File.writeTo(source, "main() { println(42) }\n".toArray())
            Compile(sdk, ["-g", source, "-o", program])
            let (rc, sections, _) = executeWithOutput("readelf", ["-wN", "-SW", "-p", ".debug_str", program])
            @Assert(rc, 0)
            let dwarf = String.fromUtf8(sections)
            @Expect(dwarf.contains(".debug_info"))
            @Expect(dwarf.contains(".debug_line"))
            @Expect(dwarf.contains("Cangjie Compiler"))
            CheckOutput(program, "42")
        })
    }

    @TestCase
    func macroLibraryExpandsInConsumer(): Unit {
        RunInChild("macroLibraryExpandsInConsumer", { root, sdk =>
            let defs = root + "/defs.cj"
            let source = root + "/consumer.cj"
            let program = root + "/consumer"
            File.writeTo(defs, """
                macro package minmac
                import std.ast.*
                public macro Id(input: Tokens): Tokens { return input }
                """.toArray())
            Compile(sdk, ["--compile-macro", defs, "-o", root])
            File.writeTo(source, """
                import minmac.*
                main() {
                    let result = @Id(771)
                    println(result)
                }
                """.toArray())
            Compile(sdk, ["--import-path", root, source, "-o", program])
            CheckOutput(program, "771")
        })
    }
}
