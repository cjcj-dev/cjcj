package cjcj::driver

import cjcj::frontend.DiagnosticEngine
import cjcj::option.*
import cjcj::option.TempFileInfo as PostlinkTempFileInfo
import std.collection.ArrayList
import std.fs.{File, removeIfExists}
import std.fs.Directory as FSDirectory
import std.unittest.*
import std.unittest.testmacro.*

// Checks the linker arguments of an executable LTO link for the given target.
private func CheckLtoLink(apple: Bool, configure: (DriverOptions) -> Unit, check: (ArrayList<String>) -> Unit): Unit {
    let root = FSDirectory.createTemp(".").toString()
    let options = DriverOptions()
    options.output = root
    options.moduleName = "postlink"
    options.outputMode = OutputMode.EXECUTABLE
    options.host.os = OSType.LINUX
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
    configure(options)
    let manager = TempFileManager.Instance()
    try {
        @Assert(manager.Init(options, false), true)
        let path = FileUtil.JoinPath(manager.GetTempFolder(), "postlink.bc")
        let modules = ArrayList<PostlinkTempFileInfo>([
            PostlinkTempFileInfo(fileName: "postlink", filePath: path, rawPath: path, isFrontendOutput: true)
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
        check(ArrayList<String>(commands[0][0].GetArgs()))
    } finally {
        manager.DeleteTempFiles()
        let _ = removeIfExists(root, recursive: true)
    }
}

private func ExpectPostlink(apple: Bool, expected: String, configure: (DriverOptions) -> Unit): Unit {
    CheckLtoLink(apple, configure) { args =>
        let passes = ArrayList<String>()
        for (arg in args) {
            if (arg.startsWith("--lto-newpm-passes=")) { passes.add(arg) }
        }
        @Assert(passes.size, 1)
        @Expect(passes[0], "--lto-newpm-passes=" + expected)
    }
}

@Test
class LTOPostlinkTest {
    @TestCase
    func PipelineKeepsTheLtoModeAndLevel(): Unit {
        for (apple in [false, true]) {
            for ((mode, name) in [(LTOMode.THIN_LTO, "cangjie-thinlto-postlink"),
                (LTOMode.FULL_LTO, "cangjie-lto-postlink")]) {
                for ((level, suffix) in [(OptimizationLevel.O0, "<O0>"), (OptimizationLevel.O1, "<O1>"),
                    (OptimizationLevel.O2, "<O2>"), (OptimizationLevel.O3, "<O3>"),
                    (OptimizationLevel.Os, "<Os>"), (OptimizationLevel.Oz, "<Oz>")]) {
                    ExpectPostlink(apple, name + suffix, { o => o.ltoMod = mode; o.optimizationLevel = level })
                }
                ExpectPostlink(apple, name + "<O0>",
                    { o => o.ltoMod = mode; o.optimizationLevel = OptimizationLevel.O2; o.disableBackendOpt = true })
            }
        }
    }

    // ThinLTO WPD uses the ThinLTO post-link pipeline now that LTOBackend forwards ImportSummary.
    @TestCase
    func ExperimentalWpdUsesTheThinPipeline(): Unit {
        for (apple in [false, true]) {
            ExpectPostlink(apple, "cangjie-thinlto-postlink<O3>",
                { o =>
                    o.ltoMod = LTOMode.THIN_LTO
                    o.enableExperimentalWpd = true
                    o.optimizationLevel = OptimizationLevel.O3
                })
        }
    }

    // Two strong definitions of one symbol must stay a link error instead of picking either one.
    @TestCase
    func DuplicateStrongSymbolsStayLinkErrors(): Unit {
        for (apple in [false, true]) {
            for (mode in [LTOMode.THIN_LTO, LTOMode.FULL_LTO]) {
                CheckLtoLink(apple, { o => o.ltoMod = mode }) { args =>
                    @Expect(args.any({ arg => arg.contains("allow-multiple-definition") || arg.contains("muldefs") }), false)
                }
            }
        }
    }

    // ld.lld loads the plugin into its own process, so the file type follows the host.
    @TestCase
    func ElfPassPluginFollowsTheHost(): Unit {
        for ((hostOS, file) in [(OSType.LINUX, "libcjcj-llvm-passes-plugin.so"),
            (OSType.WINDOWS, "libcjcj-llvm-passes-plugin.dll"), (OSType.DARWIN, "libcjcj-llvm-passes-plugin.dylib")]) {
            CheckLtoLink(false, { o => o.ltoMod = LTOMode.FULL_LTO; o.host.os = hostOS }) { args =>
                @Expect(args.any({ arg => arg.startsWith("--load-pass-plugin=") && arg.endsWith("/" + file) }), true)
            }
        }
    }
}
