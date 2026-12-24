package cjcj::driver

import cjcj::frontend.DiagnosticEngine
import cjcj::option.*
import cjcj::option.TempFileInfo as WpdFile
import cjcj::option.OrderedInput as WpdInput
import std.fs.Directory as WpdDirectory
import std.fs.removeIfExists
import std.collection.ArrayList
import std.env.getVariable
import std.unittest.*
import std.unittest.testmacro.*

private let WPD_TYPE_TESTS = "-cj-wpd-type-tests"

// Append a DSO directly so the earlier opaque-option checks cannot mask
// a regression in the scan of the actual linker arguments.
private class WpdExternalLibraryChain <: Linux_CJNATIVE {
    init(driver: Driver, options: DriverOptions, commands: ArrayList<ToolBatch>) {
        super(driver, options, commands)
    }

    protected override func GenerateLinkOptions(tool: Tool): Unit {
        super.GenerateLinkOptions(tool)
        tool.AppendArg("/external/libextra.so")
    }
}

private func checkWpdLink(configure: (DriverOptions) -> Unit, library: String, visibility: Int64,
    stripReflection!: Bool = true, externalLibrary!: Bool = false): Unit {
    let root = WpdDirectory.createTemp(".").toString()
    let opts = DriverOptions()
    opts.output = root
    opts.moduleName = "wpd"
    opts.host.os = OSType.LINUX
    opts.target.arch = ArchType.X86_64
    opts.target.os = OSType.LINUX
    opts.target.env = EnvironmentType.GNU
    opts.ltoMod = LTOMode.THIN_LTO
    opts.enableExperimentalWpd = true
    opts.disableReflection = true
    opts.indirectBuiltinDependencies.add("/sdk/std.core.cjo")
    configure(opts)
    let manager = TempFileManager.Instance()
    try {
        @Assert(manager.Init(opts, false))
        let commands = ArrayList<ToolBatch>()
        let modules = ArrayList<WpdFile>()
        let path = FileUtil.JoinPath(manager.GetTempFolder(), "wpd.bc")
        modules.add(WpdFile(fileName: "wpd", filePath: path, rawPath: path, isFrontendOutput: true))
        try (diag = DiagnosticEngine()) {
            let driver = Driver(["cjc"], diag)
            driver.cangjieHome = root
            let chain = if (externalLibrary) {
                WpdExternalLibraryChain(driver, opts, commands)
            } else {
                Linux_CJNATIVE(driver, opts, commands)
            }
            chain.ldPath = "ld.lld"
            @Assert(chain.ProcessGeneration(modules))
            @Assert(commands.size, 1)
            let args = ArrayList<String>(commands[0][0].GetArgs())
            @Expect(args.contains(library))
            @Expect(args.any({ arg => arg.startsWith("--load-pass-plugin=") &&
                arg.endsWith("/" + GetPassPluginFileName(opts.host.os)) }))
            @Expect(args.contains("/external/libextra.so"), externalLibrary)
            @Expect(args.contains("--cj-disable-lto-reflection"), stripReflection)
            var count: Int64 = 0
            for (arg in args) {
                if (arg == "--lto-whole-program-visibility") { count++ }
            }
            @Expect(count, visibility)
        }
    } finally {
        manager.DeleteTempFiles()
        let _ = removeIfExists(root, recursive: true)
    }
}

private func optLtoArgs(options: DriverOptions): ArrayList<String> {
    let args = ArrayList<String>()
    OPTSetLTOOptions({ arg => args.add(arg) }, options)
    return args
}

private func parseDriverOptions(extra: Array<String>): (Bool, DriverOptions) {
    let source = (getVariable("PROJECT_SOURCE_DIR") ?? ".") + "/packages/option/testdata/main.cj"
    let input = ArrayList<String>()
    input.add(all: ["cjc", "--target", "x86_64-unknown-linux-gnu"])
    input.add(all: extra)
    input.add(source)
    let args = ArgList()
    @Assert(CreateOptionTable().ParseArgs(input.toArray(), args), true)
    let opts = DriverOptions()
    let success = opts.ParseFromArgs(args)
    return (success, opts)
}

// Tier-3 ThinLTO WPD (docs/design/thinlto_wpd_devirtualization.md): the pre-link
// opt step gets -cj-wpd-type-tests only for --lto=thin plus --experimental-wpd.
@Test
class WPDTypeTestsForwardingTest {
    @TestCase
    func forwardsTypeTestsOnlyForThinLtoOptIn(): Unit {
        let thin = DriverOptions()
        thin.ltoMod = LTOMode.THIN_LTO
        @Expect(!optLtoArgs(thin).contains(WPD_TYPE_TESTS))
        thin.enableExperimentalWpd = true
        let thinArgs = optLtoArgs(thin)
        @Expect(thinArgs.contains("--cangjie-lto"))
        @Expect(thinArgs.contains(WPD_TYPE_TESTS))
        var forwarded = 0
        for (arg in thinArgs) {
            if (arg == WPD_TYPE_TESTS) { forwarded++ }
        }
        @Expect(forwarded, 1)

        // Full LTO WPD is deferred and non-LTO cannot resolve public type tests.
        for (mode in [LTOMode.FULL_LTO, LTOMode.NO_LTO]) {
            let options = DriverOptions()
            options.ltoMod = mode
            options.enableExperimentalWpd = true
            @Expect(!options.ShouldEmitWPDTypeTests())
            @Expect(!optLtoArgs(options).contains(WPD_TYPE_TESTS))
        }
    }

    @TestCase
    func typeTestsNeverLeakIntoOtherToolArguments(): Unit {
        let options = DriverOptions()
        options.ltoMod = LTOMode.THIN_LTO
        options.enableExperimentalWpd = true
        let args = ArrayList<String>()
        OPTSetOptions({ arg => args.add(arg) }, options)
        LLDSetLTOOptions({ arg => args.add(arg) }, options)
        @Expect(!args.contains(WPD_TYPE_TESTS))
    }

    @TestCase
    func wholeProgramVisibilityIsRestrictedToClosedExecutable(): Unit {
        let core = "/sdk/libstd.core.bc"
        checkWpdLink({ o => o.linkStatic = false }, core, 1)
        checkWpdLink({ o => o.outputMode = OutputMode.SHARED_LIB }, "-l:libcangjie-std-core.so", 0)
        checkWpdLink({ o => o.linkStaticStd = Some(false) }, "-l:libcangjie-std-core.so", 0)
        checkWpdLink({ o => o.disableReflection = false }, core, 0, stripReflection: false)
        checkWpdLink({ o => o.enableExperimentalWpd = false }, core, 0)
        checkWpdLink({ o => o.ltoMod = LTOMode.FULL_LTO }, core, 0)
    }

    @TestCase
    func externalSharedLibraryDisablesWholeProgramVisibility(): Unit {
        let core = "/sdk/libstd.core.bc"
        checkWpdLink({ o => o.linkStatic = false }, core, 1)
        checkWpdLink({ o => o.linkStatic = false }, core, 0, externalLibrary: true)
    }

    @TestCase
    func visibilityFollowsSelectedBuiltinLibraries(): Unit {
        checkWpdLink({ o =>
            o.linkStatic = false
            let _ = o.directBuiltinDependencies.add("/sdk/std.ast.cjo")
        }, "-l:libcangjie-std-ast.so", 0)
        checkWpdLink({ o =>
            o.linkStatic = true
            let _ = o.directBuiltinDependencies.add("/sdk/std.ast.cjo")
        }, "/sdk/libstd.ast.bc", 1)
        checkWpdLink({ o => let _ = o.directBuiltinDependencies.add("/sdk/std.reflect.cjo") },
            "/sdk/libstd.reflect.bc", 0, stripReflection: false)
        checkWpdLink({ o => let _ = o.indirectBuiltinDependencies.add("/sdk/std.reflect.cjo") },
            "/sdk/libstd.reflect.bc", 0, stripReflection: false)
    }

    @TestCase
    func opaqueLinkInputsPreventWholeProgramVisibility(): Unit {
        checkWpdLink({ o => o.inputLibraryOrder.add(WpdInput("external", 1)) }, "-lexternal", 0)
        checkWpdLink({ o => o.inputLinkOptionOrder.add(WpdInput("external.so.1", 1)) }, "external.so.1", 0)
        checkWpdLink({ o => o.inputLinkOptionsOrder.add(WpdInput("--as-needed external.so", 1)) }, "external.so", 0)
    }

    @TestCase
    func experimentalWpdFlagParsesForThinLtoAndFailsClosedOtherwise(): Unit {
        let (defaultOk, defaultOpts) = parseDriverOptions(["--lto=thin"])
        @Expect(defaultOk, true)
        @Expect(defaultOpts.enableExperimentalWpd, false)
        @Expect(!optLtoArgs(defaultOpts).contains(WPD_TYPE_TESTS))

        let (thinOk, thinOpts) = parseDriverOptions(["--experimental", "--lto=thin", "--experimental-wpd"])
        @Expect(thinOk, true)
        @Expect(thinOpts.ShouldEmitWPDTypeTests(), true)
        @Expect(optLtoArgs(thinOpts).contains(WPD_TYPE_TESTS))
        @Expect(GlobalOptions(thinOpts).ShouldEmitWPDTypeTests(), true)

        // Rejected without --experimental, and with --lto=full or without --lto.
        for (extra in [["--lto=thin", "--experimental-wpd"], ["--experimental", "--lto=full", "--experimental-wpd"],
            ["--experimental", "--experimental-wpd"]]) {
            let (ok, opts) = parseDriverOptions(extra)
            @Expect(ok, false)
            @Expect(!optLtoArgs(opts).contains(WPD_TYPE_TESTS))
        }
    }
}
