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
                        rawPath: path, isFrontendOutput: true))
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
                    @Assert(commands.size, if (multipleModules) { 2 } else { 1 })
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
    func LinuxFinalLinkWiresDiscardLocalAndGcSections(): Unit {
        let check = { debug: Bool, strip: Bool, sanitizer: SanitizerType, gcSec: Bool, expectX: Bool, expectGc: Bool =>
            let root = FSDirectory.createTemp(".").toString()
            let options = DriverOptions()
            options.output = root
            options.outputMode = OutputMode.EXECUTABLE
            options.moduleName = "slim_link_flags"
            options.target.arch = ArchType.X86_64
            options.target.os = OSType.LINUX
            options.target.env = EnvironmentType.GNU
            options.enableCompileDebug = debug
            options.stripSymbolTable = strip
            options.sanitizerType = sanitizer
            options.enableGcSections = gcSec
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
                    let chain = Linux_CJNATIVE(driver, options, commands)
                    chain.ldPath = "selected-ld"
                    chain.arPath = "selected-ar"
                    @Assert(chain.ProcessGeneration(modules), true)
                    @Assert(commands.size >= 1, true)
                    let args = commands[commands.size - 1][0].GetArgs()
                    var sawX = false
                    var sawGc = false
                    for (arg in args) {
                        if (arg == "-x") { sawX = true }
                        if (arg == "--gc-sections") { sawGc = true }
                    }
                    @Expect(sawX, expectX)
                    @Expect(sawGc, expectGc)
                }
            } finally {
                manager.DeleteTempFiles()
                let _ = removeIfExists(root, recursive: true)
            }
        }
        check(false, false, SanitizerType.NONE, true, true, true)
        check(true, false, SanitizerType.NONE, false, false, false)
        check(false, true, SanitizerType.NONE, true, false, true)
        check(false, false, SanitizerType.ADDRESS, false, false, false)
    }
}
