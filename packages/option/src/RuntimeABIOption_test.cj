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
    func DefaultAndExplicitLegacyAreIdentical(): Unit {
        let (defaultParsed, defaults) = parseRuntimeABIOptions(["cjc", RUNTIME_ABI_INPUT])
        let (legacyParsed, legacy) = parseRuntimeABIOptions(["cjc", "--runtime-abi=legacy-c", RUNTIME_ABI_INPUT])
        @Assert(defaultParsed && legacyParsed)
        @Expect(defaults.runtimeABI == RuntimeABI.LEGACY_C)
        @Expect(legacy.runtimeABI == RuntimeABI.LEGACY_C)
        @Expect(defaults.ToSerialized() == legacy.ToSerialized())
        for (item in defaults.ToSerialized()) {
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
        @Expect(options.runtimeABI == RuntimeABI.LEGACY_C)
    }
}
