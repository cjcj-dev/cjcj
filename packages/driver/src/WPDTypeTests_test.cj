package cjcj::driver

import cjcj::option.*
import std.collection.ArrayList
import std.env.getVariable
import std.unittest.*
import std.unittest.testmacro.*

private let WPD_TYPE_TESTS = "-cj-wpd-type-tests"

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
        let executable = DriverOptions()
        executable.ltoMod = LTOMode.THIN_LTO
        executable.enableExperimentalWpd = true
        executable.disableReflection = true
        let exeArgs = ArrayList<String>()
        LLDSetLTOOptions({ arg => exeArgs.add(arg) }, executable)
        @Expect(exeArgs.contains("-plugin-opt=whole-program-visibility"), true)

        let dylib = DriverOptions()
        dylib.ltoMod = LTOMode.THIN_LTO
        dylib.enableExperimentalWpd = true
        dylib.disableReflection = true
        dylib.outputMode = OutputMode.SHARED_LIB
        let dylibArgs = ArrayList<String>()
        LLDSetLTOOptions({ arg => dylibArgs.add(arg) }, dylib)
        @Expect(dylibArgs.contains("-plugin-opt=whole-program-visibility"), false)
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
