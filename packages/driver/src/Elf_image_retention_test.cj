package cjcj::driver

import cjcj::frontend.DiagnosticEngine
import cjcj::option.*
import cjcj::option.TempFileInfo as ImageRetentionTempFileInfo
import std.collection.ArrayList
import std.fs.removeIfExists
import std.fs.Directory as FSDirectory
import std.unittest.*
import std.unittest.testmacro.*

// Inspect the actual final-link and partial-link tasks. Execution of the public
// installed compiler and native loader is a separate product consumer check.
private func CheckElfImageRetention(mode: OutputMode, multipleModules: Bool): Unit {
    for (environment in [EnvironmentType.ANDROID, EnvironmentType.OHOS]) {
        for (arch in [ArchType.X86_64, ArchType.AARCH64]) {
            let root = FSDirectory.createTemp(".").toString()
            let options = DriverOptions()
            options.output = root
            options.outputMode = mode
            options.moduleName = "image_retention"
            options.target.arch = arch
            options.target.os = OSType.LINUX
            options.target.env = environment
            options.target.apiLevel = "31"
            let manager = TempFileManager.Instance()
            try {
                @Assert(manager.Init(options, false), true)
                let commands = ArrayList<ToolBatch>()
                let modules = ArrayList<ImageRetentionTempFileInfo>()
                for (name in if (multipleModules) { ["0-image", "1-image"] } else { ["image"] }) {
                    let path = FileUtil.JoinPath(manager.GetTempFolder(), name + ".o")
                    modules.add(ImageRetentionTempFileInfo(fileName: name, filePath: path,
                        rawPath: path, isFrontendOutput: true, isPartitionOutput: multipleModules))
                }
                try (diag = DiagnosticEngine()) {
                    let driver = Driver(["cjc"], diag)
                    driver.cangjieHome = "/selected runtime"
                    let chain: Gnu = if (environment == EnvironmentType.ANDROID) {
                        Android_CJNATIVE(driver, options, commands)
                    } else { Ohos_CJNATIVE(driver, options, commands) }
                    chain.ldPath = "selected-ld"
                    chain.arPath = "selected-ar"
                    @Assert(chain.ProcessGeneration(modules), true)
                    let expectsPartialLink = multipleModules && mode == OutputMode.OBJ
                    @Assert(commands.size, if (expectsPartialLink) { 2 } else { 1 })
                    for (batchIndex in 0..commands.size) {
                        @Assert(commands[batchIndex].size, 1)
                        let args = commands[batchIndex][0].GetArgs()
                        var count = 0
                        for (index in 0..args.size) {
                            if (args[index] == "nodelete") {
                                @Assert(index > 0, true)
                                @Expect(args[index - 1], "-z")
                                count++
                            }
                        }
                        let finalShared = mode == OutputMode.SHARED_LIB && batchIndex == commands.size - 1
                        @Expect(count, if (finalShared) { 1 } else { 0 })
                    }
                }
            } finally {
                manager.DeleteTempFiles()
                let _ = removeIfExists(root, recursive: true)
            }
        }
    }
}

@Test
class ElfImageRetentionTest {
    @TestCase
    func SharedImagesRetainTheirExactNativeInstance(): Unit {
        CheckElfImageRetention(OutputMode.SHARED_LIB, false)
    }

    @TestCase
    func ExecutablesKeepTheirLinkPolicy(): Unit {
        CheckElfImageRetention(OutputMode.EXECUTABLE, false)
    }

    @TestCase
    func StaticArchivesHaveNoNativeLifetimeFlag(): Unit {
        CheckElfImageRetention(OutputMode.STATIC_LIB, false)
    }

    @TestCase
    func ReusableObjectsHaveNoNativeLifetimeFlag(): Unit {
        CheckElfImageRetention(OutputMode.OBJ, false)
    }

    @TestCase
    func PartialLinkDoesNotAcquireTheFinalImageFlag(): Unit {
        CheckElfImageRetention(OutputMode.OBJ, true)
        CheckElfImageRetention(OutputMode.SHARED_LIB, true)
    }

    @TestCase
    func Arm32LinuxGnuSetsSoftFloatDynamicLinker(): Unit {
        let root = FSDirectory.createTemp(".").toString()
        let options = DriverOptions()
        options.output = root
        options.outputMode = OutputMode.EXECUTABLE
        options.moduleName = "arm32_interp"
        options.target.arch = ArchType.ARM32
        options.target.os = OSType.LINUX
        options.target.env = EnvironmentType.GNU
        let manager = TempFileManager.Instance()
        try {
            @Assert(manager.Init(options, false), true)
            let commands = ArrayList<ToolBatch>()
            let modules = ArrayList<ImageRetentionTempFileInfo>()
            let path = FileUtil.JoinPath(manager.GetTempFolder(), "arm32_interp.o")
            modules.add(ImageRetentionTempFileInfo(fileName: "arm32_interp", filePath: path,
                rawPath: path, isFrontendOutput: true))
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = "/selected runtime"
                let chain = Linux_CJNATIVE(driver, options, commands)
                chain.ldPath = "selected-ld"
                chain.arPath = "selected-ar"
                @Assert(chain.ProcessGeneration(modules), true)
                @Assert(commands.size >= 1, true)
                let args = commands[commands.size - 1][0].GetArgs()
                var dynLinker = ""
                for (index in 0..args.size) {
                    if (args[index] == "-dynamic-linker" && index + 1 < args.size) {
                        dynLinker = args[index + 1]
                    }
                }
                @Assert(dynLinker, "/lib/ld-linux.so.3")
            }
        } finally {
            manager.DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func UnknownArchLinuxGnuOmitsEmptyDynamicLinker(): Unit {
        let root = FSDirectory.createTemp(".").toString()
        let options = DriverOptions()
        options.output = root
        options.outputMode = OutputMode.EXECUTABLE
        options.moduleName = "unknown_interp"
        options.target.arch = ArchType.UNKNOWN
        options.target.os = OSType.LINUX
        options.target.env = EnvironmentType.GNU
        let manager = TempFileManager.Instance()
        try {
            @Assert(manager.Init(options, false), true)
            let commands = ArrayList<ToolBatch>()
            let modules = ArrayList<ImageRetentionTempFileInfo>()
            let path = FileUtil.JoinPath(manager.GetTempFolder(), "unknown_interp.o")
            modules.add(ImageRetentionTempFileInfo(fileName: "unknown_interp", filePath: path,
                rawPath: path, isFrontendOutput: true))
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = "/selected runtime"
                let chain = Linux_CJNATIVE(driver, options, commands)
                chain.ldPath = "selected-ld"
                chain.arPath = "selected-ar"
                @Assert(chain.ProcessGeneration(modules), true)
                @Assert(commands.size >= 1, true)
                let args = commands[commands.size - 1][0].GetArgs()
                var sawDynLinker = false
                for (arg in args) {
                    if (arg == "-dynamic-linker") {
                        sawDynLinker = true
                    }
                }
                @Assert(sawDynLinker, false)
            }
        } finally {
            manager.DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func LinuxFinalLinkWiresStripPolicyAndGcSections(): Unit {
        let check = { env: EnvironmentType, mode: OutputMode, configure: (DriverOptions) -> Unit,
            expectS: Bool, expectStripDebug: Bool, expectX: Bool, expectGc: Bool =>
            let root = FSDirectory.createTemp(".").toString()
            let options = DriverOptions()
            options.output = root
            options.outputMode = mode
            options.moduleName = "slim_link_flags"
            options.target.arch = ArchType.X86_64
            options.target.os = OSType.LINUX
            options.target.env = env
            options.target.apiLevel = "31"
            configure(options)
            let manager = TempFileManager.Instance()
            try {
                @Assert(manager.Init(options, false), true)
                let commands = ArrayList<ToolBatch>()
                let modules = ArrayList<ImageRetentionTempFileInfo>()
                let path = FileUtil.JoinPath(manager.GetTempFolder(), "slim_link_flags.o")
                modules.add(ImageRetentionTempFileInfo(fileName: "slim_link_flags", filePath: path,
                    rawPath: path, isFrontendOutput: true))
                try (diag = DiagnosticEngine()) {
                    let driver = Driver(["cjc"], diag)
                    driver.cangjieHome = "/selected runtime"
                    let chain: Gnu = match (env) {
                        case EnvironmentType.OHOS => Ohos_CJNATIVE(driver, options, commands)
                        case EnvironmentType.ANDROID => Android_CJNATIVE(driver, options, commands)
                        case _ => Linux_CJNATIVE(driver, options, commands)
                    }
                    chain.ldPath = "selected-ld"
                    chain.arPath = "selected-ar"
                    @Assert(chain.ProcessGeneration(modules), true)
                    @Assert(commands.size >= 1, true)
                    let args = commands[commands.size - 1][0].GetArgs()
                    var sawS = false
                    var sawStripDebug = false
                    var sawX = false
                    var sawGc = false
                    for (arg in args) {
                        if (arg == "-s") { sawS = true }
                        if (arg == "--strip-debug") { sawStripDebug = true }
                        if (arg == "-x") { sawX = true }
                        if (arg == "--gc-sections") { sawGc = true }
                    }
                    @Expect(sawS, expectS)
                    @Expect(sawStripDebug, expectStripDebug)
                    @Expect(sawX, expectX)
                    @Expect(sawGc, expectGc)
                }
            } finally {
                manager.DeleteTempFiles()
                let _ = removeIfExists(root, recursive: true)
            }
        }
        for (env in [EnvironmentType.GNU, EnvironmentType.OHOS, EnvironmentType.ANDROID]) {
            // Default non-debug executable gets -s (implies --strip-debug, no -x needed).
            check(env, OutputMode.EXECUTABLE, { o => o.enableGcSections = true }, true, false, false, true)
            // Shared library keeps -x + --strip-debug and does not get default -s.
            check(env, OutputMode.SHARED_LIB, { o => o.enableGcSections = true }, false, true, true, true)
            // Explicit --strip-all strips shared libraries too.
            check(env, OutputMode.SHARED_LIB, { o => o.stripSymbolTable = true; o.enableGcSections = true },
                true, false, false, true)
            // -g preserves full symbols and DWARF.
            check(env, OutputMode.EXECUTABLE, { o => o.enableCompileDebug = true; o.enableGcSections = false },
                false, false, false, false)
            // Sanitizer, sancov, coverage, PGO-gen, and hot-reload keep full symbols on executables.
            check(env, OutputMode.EXECUTABLE, { o => o.sanitizerType = SanitizerType.ADDRESS; o.enableGcSections = false },
                false, true, false, false)
            check(env, OutputMode.EXECUTABLE, { o => o.sancovOption.tracePCGuard = true; o.enableGcSections = false },
                false, true, false, false)
            check(env, OutputMode.EXECUTABLE, { o => o.enableCoverage = true; o.enableGcSections = false },
                false, true, false, false)
            check(env, OutputMode.EXECUTABLE, { o => o.enablePgoInstrGen = true; o.enableGcSections = false },
                false, true, false, false)
            check(env, OutputMode.EXECUTABLE, { o => o.enableHotReload = true; o.enableGcSections = false },
                false, true, false, false)
        }
    }
}
