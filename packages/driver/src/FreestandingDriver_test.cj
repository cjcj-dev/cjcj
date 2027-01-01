package cjcj::driver

import cjcj::frontend.DiagnosticEngine
import cjcj::option.*
import cjcj::option.OrderedInput as FreestandingOrderedInput
import cjcj::option.TempFileInfo as FreestandingTempFileInfo
import std.collection.ArrayList
import std.fs.{File, removeIfExists}
import std.fs.Directory as FSDirectory
import std.unittest.*
import std.unittest.testmacro.*

private func CountExactArg(args: Array<String>, needle: String): Int64 {
    var count = 0
    for (arg in args) {
        if (arg == needle) {
            count++
        }
    }
    return count
}

private func CountSubstringArg(args: Array<String>, sub: String): Int64 {
    var count = 0
    for (arg in args) {
        if (arg.contains(sub)) {
            count++
        }
    }
    return count
}

private func AssertZeroHostedLinkDeps(args: Array<String>): Unit {
    @Expect(CountSubstringArg(args, "cjstart.o"), 0)
    @Expect(CountSubstringArg(args, "cjstartdllentry.o"), 0)
    @Expect(CountSubstringArg(args, "__CJ_DllMainCRTStartupV1"), 0)
    @Expect(CountSubstringArg(args, "cangjie-runtime"), 0)
    @Expect(CountSubstringArg(args, "cangjie-thread"), 0)
    @Expect(CountSubstringArg(args, "cangjie-std-"), 0)
    @Expect(CountExactArg(args, "-lstdc++"), 0)
    @Expect(CountExactArg(args, "-lc++"), 0)
    @Expect(CountExactArg(args, "-l:libc++.a"), 0)
    @Expect(CountSubstringArg(args, "CJ_MRT_CjRuntimeInit"), 0)
    @Expect(CountSubstringArg(args, "CJ_MRT_PreInitializePackage"), 0)
}

private func BuildGnuLinkArgs(os: OSType, env: EnvironmentType, mode: OutputMode, freestanding: Bool,
    staticLink!: Bool = false, ast!: Bool = false, ffi!: Bool = false, legacy!: Bool = false,
    optLevel!: OptimizationLevel = OptimizationLevel.O0,
    enableRelr!: Bool = false, ldPath!: String = "/path/to/ld.lld"): Array<String> {
    let root = FSDirectory.createTemp(".").toString()
    let options = DriverOptions()
    options.output = root
    options.outputMode = mode
    options.moduleName = "fs_gnu"
    options.target.arch = ArchType.X86_64
    options.target.os = os
    options.target.env = env
    if (env == EnvironmentType.ANDROID || env == EnvironmentType.OHOS) {
        options.target.apiLevel = "31"
    }
    options.freestanding = freestanding
    options.linkStatic = staticLink
    if (ast) { options.directBuiltinDependencies.add("std.ast.cjo") }
    if (ffi) { options.inputLibraryOrder.add(FreestandingOrderedInput("foreign", 1u64)) }
    if (legacy) { options.runtimeABI = RuntimeABI.LEGACY_C }
    options.optimizationLevel = optLevel
    if (enableRelr) {
        options.environment.allVariables["CJCJ_ENABLE_RELR"] = "1"
    }
    options.directBuiltinDependencies.add("std.core.cjo")
    options.indirectBuiltinDependencies.add("std.math.cjo")
    let manager = TempFileManager.Instance()
    try {
        @Assert(manager.Init(options, false), true)
        let commands = ArrayList<ToolBatch>()
        let modules = ArrayList<FreestandingTempFileInfo>()
        let input = FileUtil.JoinPath(manager.GetTempFolder(), "fs_gnu.o")
        modules.add(FreestandingTempFileInfo(fileName: "fs_gnu", filePath: input,
            rawPath: input, isFrontendOutput: true))
        try (diag = DiagnosticEngine()) {
            let driver = Driver(["cjc"], diag)
            driver.cangjieHome = "/sdk-home"
            let chain: Gnu = if (os == OSType.WINDOWS) {
                MinGW_CJNATIVE(driver, options, commands)
            } else if (env == EnvironmentType.ANDROID) {
                Android_CJNATIVE(driver, options, commands)
            } else if (env == EnvironmentType.OHOS) {
                Ohos_CJNATIVE(driver, options, commands)
            } else {
                Linux_CJNATIVE(driver, options, commands)
            }
            chain.ldPath = ldPath
            chain.arPath = "selected-ar"
            @Assert(chain.ProcessGeneration(modules), true)
            @Assert(commands.size, 1)
            @Assert(commands[0].size, 1)
        }
        return commands[0][0].GetArgs()
    } finally {
        manager.DeleteTempFiles()
        let _ = removeIfExists(root, recursive: true)
    }
}

private func BuildAppleLinkArgs(os: OSType, mode: OutputMode, freestanding: Bool,
    staticRuntime!: Bool = false, ffi!: Bool = false): Array<String> {
    let root = FSDirectory.createTemp(".").toString()
    let options = DriverOptions()
    options.output = root
    options.outputMode = mode
    options.moduleName = "fs_apple"
    options.host.os = OSType.LINUX
    options.target.vendor = Vendor.APPLE
    options.target.arch = ArchType.X86_64
    options.target.os = os
    if (os == OSType.IOS) {
        options.target.env = EnvironmentType.SIMULATOR
    }
    options.sysroot = root
    options.freestanding = freestanding
    options.linkStatic = staticRuntime
    if (ffi) { options.inputLibraryOrder.add(FreestandingOrderedInput("foreign", 1u64)) }
    options.directBuiltinDependencies.add("std.core.cjo")
    options.directBuiltinDependencies.add("std.ast.cjo")
    File.writeTo(FileUtil.JoinPath(root, "SDKSettings.json"), "{\"Version\": \"15.0\"}".toArray())
    let manager = TempFileManager.Instance()
    try {
        @Assert(manager.Init(options, false), true)
        let commands = ArrayList<ToolBatch>()
        try (diag = DiagnosticEngine()) {
            let driver = Driver(["cjc"], diag)
            driver.cangjieHome = root
            let chain: ToolChain = if (os == OSType.IOS) {
                IOS_CJNATIVE(driver, options, commands)
            } else {
                Darwin_CJNATIVE(driver, options, commands)
            }
            @Assert(chain.ProcessGeneration(ArrayList<FreestandingTempFileInfo>()), true)
            @Assert(!commands.isEmpty())
        }
        return commands[0][0].GetArgs()
    } finally {
        manager.DeleteTempFiles()
        let _ = removeIfExists(root, recursive: true)
    }
}

private func BuildWasmLinkArgs(os: OSType, freestanding: Bool): Array<String> {
    let root = FSDirectory.createTemp(".").toString()
    let options = DriverOptions()
    options.output = root
    options.outputMode = OutputMode.EXECUTABLE
    options.moduleName = "fs_wasm"
    options.target.arch = ArchType.WASM32
    options.target.os = os
    options.freestanding = freestanding
    let wasmLibDir = FileUtil.JoinPath(FileUtil.JoinPath(root, "lib"), options.GetCangjieLibTargetPathName())
    FSDirectory.create(wasmLibDir, recursive: true)
    File.writeTo(FileUtil.JoinPath(wasmLibDir, "libcangjie-std-core.a"), Array<UInt8>())
    options.directBuiltinDependencies.add("/sdk/modules/wasm32_wasi_cjnative/std.core.cjo")
    let manager = TempFileManager.Instance()
    try {
        @Assert(manager.Init(options, false), true)
        let commands = ArrayList<ToolBatch>()
        try (diag = DiagnosticEngine()) {
            let driver = Driver(["cjc"], diag)
            driver.cangjieHome = root
            let chain = Wasm_CJNATIVE(driver, options, commands)
            chain.ldPath = "wasm-ld"
            @Assert(chain.ProcessGeneration(ArrayList<FreestandingTempFileInfo>()), true)
            @Assert(!commands.isEmpty())
        }
        return commands[0][0].GetArgs()
    } finally {
        manager.DeleteTempFiles()
        let _ = removeIfExists(root, recursive: true)
    }
}

@Test
class FreestandingDriverTest {
    @TestCase
    func StaticHostedLinksOmitCxxForPureAstAndRetainCxxForForeignOrLegacyRuntime(): Unit {
        for ((os, lib) in [(OSType.LINUX, "-lstdc++"), (OSType.WINDOWS, "-l:libc++.a")]) {
            for ((ast, ffi, legacy, expectCxx) in [
                (true, false, false, 0),
                (false, true, false, 1),
                (false, false, true, 1),
                (true, true, true, 1)
            ]) {
                let args = BuildGnuLinkArgs(os, EnvironmentType.GNU, OutputMode.EXECUTABLE, false,
                    staticLink: true, ast: ast, ffi: ffi, legacy: legacy)
                @Expect(CountExactArg(args, lib), expectCxx)
                if (ast) { @Expect(CountSubstringArg(args, "std-astFFI"), 1) }
                if (ffi) { @Expect(CountExactArg(args, "-lforeign"), 1) }
            }
        }
        let androidAst = BuildGnuLinkArgs(OSType.LINUX, EnvironmentType.ANDROID, OutputMode.EXECUTABLE, false,
            staticLink: true, ast: true)
        @Expect(CountSubstringArg(androidAst, "std-astFFI"), 1)
        @Expect(CountExactArg(androidAst, "-lc++"), 0)
        @Expect(CountExactArg(androidAst, "-lunwind"), 0)
        @Expect(CountExactArg(androidAst, "-lgcc_s"), 0)
    }

    @TestCase
    func LinuxOmitsCjstartRuntimeStdcppAndStdArchivesWhenFreestanding(): Unit {
        for (mode in [OutputMode.EXECUTABLE, OutputMode.SHARED_LIB]) {
            for (staticLink in [false, true]) {
                if (mode == OutputMode.SHARED_LIB && staticLink) {
                    continue
                }
                let hosted = BuildGnuLinkArgs(OSType.LINUX, EnvironmentType.GNU, mode, false, staticLink: staticLink)
                @Expect(CountSubstringArg(hosted, "cjstart.o"), 1)
                @Expect(CountSubstringArg(hosted, "cangjie-runtime") >= 1)
                @Expect(CountSubstringArg(hosted, "cangjie-std-core") >= 1)
                @Expect(CountExactArg(hosted, "-lstdc++"), 0)

                let fs = BuildGnuLinkArgs(OSType.LINUX, EnvironmentType.GNU, mode, true, staticLink: staticLink)
                AssertZeroHostedLinkDeps(fs)
                @Expect(CountExactArg(fs, "-lc") >= 1)
            }
        }
    }

    @TestCase
    func MinGWOmitsCjstartDllEntryRuntimeAndLibcxxWhenFreestanding(): Unit {
        let hostedDll = BuildGnuLinkArgs(OSType.WINDOWS, EnvironmentType.GNU, OutputMode.SHARED_LIB, false)
        @Expect(CountSubstringArg(hostedDll, "cjstartdllentry.o"), 1)
        @Expect(CountSubstringArg(hostedDll, "cjstart.o"), 1)
        @Expect(CountSubstringArg(hostedDll, "__CJ_DllMainCRTStartupV1"), 1)
        @Expect(CountSubstringArg(hostedDll, "cangjie-runtime") >= 1)

        let hostedExeStatic = BuildGnuLinkArgs(OSType.WINDOWS, EnvironmentType.GNU, OutputMode.EXECUTABLE, false,
            staticLink: true)
        @Expect(CountExactArg(hostedExeStatic, "-l:libc++.a"), 0)

        for (mode in [OutputMode.EXECUTABLE, OutputMode.SHARED_LIB]) {
            let fs = BuildGnuLinkArgs(OSType.WINDOWS, EnvironmentType.GNU, mode, true,
                staticLink: mode == OutputMode.EXECUTABLE)
            AssertZeroHostedLinkDeps(fs)
        }
    }

    @TestCase
    func AndroidAndOhosOmitCjstartAndRuntimeWhenFreestanding(): Unit {
        for (env in [EnvironmentType.ANDROID, EnvironmentType.OHOS]) {
            let hosted = BuildGnuLinkArgs(OSType.LINUX, env, OutputMode.SHARED_LIB, false)
            @Expect(CountSubstringArg(hosted, "cjstart.o"), 1)
            @Expect(CountSubstringArg(hosted, "cangjie-runtime") >= 1)

            let fs = BuildGnuLinkArgs(OSType.LINUX, env, OutputMode.SHARED_LIB, true)
            AssertZeroHostedLinkDeps(fs)
        }
    }

    @TestCase
    func DarwinAndIosOmitCjstartRuntimeLibcxxAndStdWhenFreestanding(): Unit {
        for (os in [OSType.DARWIN, OSType.IOS]) {
            let hosted = BuildAppleLinkArgs(os, OutputMode.EXECUTABLE, false, staticRuntime: true)
            @Expect(CountSubstringArg(hosted, "cjstart.o"), 1)
            @Expect(CountSubstringArg(hosted, "cangjie-runtime") >= 1)
            @Expect(CountSubstringArg(hosted, "cangjie-std-core") >= 1)
            @Expect(CountSubstringArg(hosted, "std-astFFI"), 1)
            @Expect(CountExactArg(hosted, "-lc++"), 0)

            let fs = BuildAppleLinkArgs(os, OutputMode.EXECUTABLE, true, staticRuntime: true, ffi: true)
            AssertZeroHostedLinkDeps(fs)
        }
        let darwinFfi = BuildAppleLinkArgs(OSType.DARWIN, OutputMode.EXECUTABLE, false, staticRuntime: true, ffi: true)
        @Expect(CountExactArg(darwinFfi, "-lc++"), 1)
    }

    @TestCase
    func WasmWasiAndJsOmitRuntimeStdAndManagedExportsWhenFreestanding(): Unit {
        let hostedWasi = BuildWasmLinkArgs(OSType.WASI, false)
        @Expect(CountSubstringArg(hostedWasi, "libcangjie-runtime.a"), 1)
        @Expect(CountSubstringArg(hostedWasi, "libcangjie-std-core.a"), 1)

        let fsWasi = BuildWasmLinkArgs(OSType.WASI, true)
        AssertZeroHostedLinkDeps(fsWasi)

        let hostedJs = BuildWasmLinkArgs(OSType.JS, false)
        @Expect(CountSubstringArg(hostedJs, "CJ_MRT_CjRuntimeInit"), 1)
        @Expect(CountSubstringArg(hostedJs, "CJ_MRT_PreInitializePackage"), 1)

        let fsJs = BuildWasmLinkArgs(OSType.JS, true)
        AssertZeroHostedLinkDeps(fsJs)
    }

    @TestCase
    func OptPipelineUsesVanillaModuleDefaultInsteadOfCangjiePipelineWhenFreestanding(): Unit {
        let hosted = DriverOptions()
        hosted.optimizationLevel = OptimizationLevel.O2
        let hostedPasses = ArrayList<String>()
        OPTSetOptimizationLevelOptions({ p => hostedPasses.add(p) }, hosted)
        @Expect(hostedPasses.toArray(), ["cangjie-o2"])

        let fs = DriverOptions()
        fs.freestanding = true
        fs.optimizationLevel = OptimizationLevel.O2
        let fsPassesO2 = ArrayList<String>()
        OPTSetOptimizationLevelOptions({ p => fsPassesO2.add(p) }, fs)
        @Expect(fsPassesO2.toArray(), ["module(default<O2>)"])

        fs.optimizationLevel = OptimizationLevel.O0
        let fsPassesO0 = ArrayList<String>()
        OPTSetOptimizationLevelOptions({ p => fsPassesO0.add(p) }, fs)
        @Expect(fsPassesO0.toArray(), ["module(default<O0>)"])

        fs.target.arch = ArchType.WASM32
        fs.target.os = OSType.WASI
        fs.optimizationLevel = OptimizationLevel.O2
        let fsWasmPasses = ArrayList<String>()
        OPTSetOptimizationLevelOptions({ p => fsWasmPasses.add(p) }, fs)
        @Expect(fsWasmPasses.toArray(), ["cj-wasm-lower-addrspace,module(default<O2>)"])
    }

    @TestCase
    func ElfPerformanceLinkFlagsAreOptimizedAndRelrIsOptIn(): Unit {
        let o2 = BuildGnuLinkArgs(OSType.LINUX, EnvironmentType.GNU, OutputMode.EXECUTABLE, true,
            optLevel: OptimizationLevel.O2, ldPath: "/path/to/ld.lld")
        @Expect(CountExactArg(o2, "--icf=safe"), 1)
        @Expect(CountExactArg(o2, "--pack-dyn-relocs=relr"), 0)

        let relr = BuildGnuLinkArgs(OSType.LINUX, EnvironmentType.GNU, OutputMode.EXECUTABLE, true,
            optLevel: OptimizationLevel.O3, enableRelr: true, ldPath: "/path/to/ld.lld")
        @Expect(CountExactArg(relr, "--icf=safe"), 1)
        @Expect(CountExactArg(relr, "--pack-dyn-relocs=relr"), 1)

        let android = BuildGnuLinkArgs(OSType.LINUX, EnvironmentType.ANDROID, OutputMode.SHARED_LIB, true,
            optLevel: OptimizationLevel.O2, enableRelr: true)
        @Expect(CountExactArg(android, "--icf=safe"), 0)
        @Expect(CountExactArg(android, "--pack-dyn-relocs=relr"), 0)

        let gnuLd = BuildGnuLinkArgs(OSType.LINUX, EnvironmentType.GNU, OutputMode.EXECUTABLE, true,
            optLevel: OptimizationLevel.O3, enableRelr: true, ldPath: "/usr/bin/ld")
        @Expect(CountExactArg(gnuLd, "--icf=safe"), 0)
        @Expect(CountExactArg(gnuLd, "--pack-dyn-relocs=relr"), 0)
    }
}
