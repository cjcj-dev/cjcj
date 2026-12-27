package cjcj::option

import std.unittest.*
import std.unittest.testmacro.*

private let RUNTIME_ABI_INPUT = "packages/option/testdata/main.cj"

private func parseRuntimeABIOptions(args: Array<String>, frontendMode!: Bool = false): (Bool, GlobalOptions) {
    let argList = ArgList()
    let options = GlobalOptions()
    if (!CreateOptionTable(frontendMode: frontendMode).ParseArgs(args, argList)) {
        return (false, options)
    }
    return (options.ParseFromArgs(argList), options)
}

@Test
class RuntimeABIOptionTest {
    @TestCase
    func DefaultFollowsTheTarget(): Unit {
        for ((arch, os, env, expected) in [
            (ArchType.X86_64, OSType.LINUX, EnvironmentType.GNU, true),
            (ArchType.AARCH64, OSType.LINUX, EnvironmentType.GNU, true),
            (ArchType.X86_64, OSType.LINUX, EnvironmentType.OHOS, true),
            (ArchType.AARCH64, OSType.LINUX, EnvironmentType.OHOS, true),
            (ArchType.AARCH64, OSType.LINUX, EnvironmentType.ANDROID, true),
            (ArchType.ARM32, OSType.LINUX, EnvironmentType.GNU, false),
            (ArchType.X86_64, OSType.WINDOWS, EnvironmentType.GNU, true),
            (ArchType.X86_64, OSType.DARWIN, EnvironmentType.NOT_AVAILABLE, true),
            (ArchType.AARCH64, OSType.DARWIN, EnvironmentType.NOT_AVAILABLE, true),
            (ArchType.AARCH64, OSType.IOS, EnvironmentType.NOT_AVAILABLE, true),
            (ArchType.X86_64, OSType.IOS, EnvironmentType.SIMULATOR, true),
            (ArchType.ARM64, OSType.IOS, EnvironmentType.SIMULATOR, true),
            (ArchType.WASM32, OSType.WASI, EnvironmentType.NOT_AVAILABLE, false),
            (ArchType.WASM32, OSType.WASIP2, EnvironmentType.NOT_AVAILABLE, false),
            (ArchType.WASM32, OSType.WASIP3, EnvironmentType.NOT_AVAILABLE, false),
            (ArchType.WASM32, OSType.JS, EnvironmentType.NOT_AVAILABLE, false)
        ]) {
            let options = GlobalOptions()
            options.target.arch = arch
            options.target.os = os
            options.target.env = env
            @Expect(options.IsCangjieRuntimeABI(), expected)
            @Expect(options.ToSerialized().contains("runtime-abi=cangjie"), expected)
            // An explicit value always replaces the default.
            options.runtimeABI = RuntimeABI.LEGACY_C
            @Expect(GlobalOptions(options).IsCangjieRuntimeABI(), false)
            options.runtimeABI = RuntimeABI.CANGJIE
            @Expect(GlobalOptions(options).IsCangjieRuntimeABI(), true)
        }
    }

    @TestCase
    func ExplicitLegacyReplacesTheDefault(): Unit {
        let (parsed, legacy) = parseRuntimeABIOptions(["cjc", "--runtime-abi=legacy-c", RUNTIME_ABI_INPUT])
        @Assert(parsed)
        @Expect(!legacy.IsCangjieRuntimeABI())
        for (item in legacy.ToSerialized()) {
            @Expect(!item.startsWith("runtime-abi"))
        }
    }

    @TestCase
    func CangjieIsParsedCopiedAndSerialized(): Unit {
        for ((frontendMode, args) in [
            (false, ["cjc", "--runtime-abi=cangjie", RUNTIME_ABI_INPUT]),
            (false, ["cjc", "--runtime-abi", "cangjie", RUNTIME_ABI_INPUT]),
            (true, ["cjc-frontend", "--runtime-abi=cangjie", RUNTIME_ABI_INPUT])
        ]) {
            let (parsed, options) = parseRuntimeABIOptions(args, frontendMode: frontendMode)
            @Assert(parsed)
            @Expect(options.IsCangjieRuntimeABI())
            // The serialized options are part of the incremental compilation key.
            var occurrences = 0
            for (item in options.ToSerialized()) {
                if (item == "runtime-abi=cangjie") { occurrences++ }
            }
            @Expect(occurrences, 1)
        }
    }

    @TestCase
    func UnknownValueIsRejected(): Unit {
        let (parsed, options) = parseRuntimeABIOptions(["cjc", "--runtime-abi=c", RUNTIME_ABI_INPUT])
        @Expect(!parsed)
        @Expect(options.runtimeABI.isNone())
    }
}
