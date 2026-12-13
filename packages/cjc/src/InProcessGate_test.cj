package cjc

import cjcj::driver.{Driver, DriverFrontendOptions, HostTripleInfo}
@When[os == "Linux"]
import cjcj::driver.StringifyEnvironment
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
    let published = ArrayList<TempFileInfo>()
    options.streamFinalizedModules = true
    options.bitcodeReady = Some({ file =>
        published.add(file)
        true
    })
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
            @Expect(published.size, 0)
            @Assert(attempts.size, 1)
            @Expect(attempts[0].contains("--cangjie-pipeline"))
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
