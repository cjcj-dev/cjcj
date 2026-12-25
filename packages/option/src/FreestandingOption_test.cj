package cjcj::option

import std.unittest.*
import std.unittest.testmacro.*
import std.core.Option as CoreOption

private func freestandingParse(args: Array<String>, frontendMode!: Bool = false): (Bool, ArgList) {
    let table = CreateOptionTable(frontendMode: frontendMode)
    let argList = ArgList()
    let succ = table.ParseArgs(args, argList)
    return (succ, argList)
}

private func freestandingArg(argList: ArgList): CoreOption<OptionArgInstance> {
    for (arg in argList.args) {
        if (let Some(opt) <- (arg as OptionArgInstance)) {
            if (opt.info.GetID() == ID.FREESTANDING) {
                return Some(opt)
            }
        }
    }
    return None
}

private func serializedContains(opts: GlobalOptions, token: String): Bool {
    for (item in opts.ToSerialized()) {
        if (item == token) {
            return true
        }
    }
    return false
}

private let FS_INPUT = "packages/option/testdata/main.cj"

@Test
class FreestandingOptionTest {
    @TestCase
    func DefaultsOffInHostedMode(): Unit {
        let opts = GlobalOptions()
        @Expect(!opts.freestanding)
        @Expect(opts.implicitPrelude)
        @Expect(!opts.disableReflection)
        @Expect(!serializedContains(opts, "freestanding"))

        let (succ, argList) = freestandingParse(["cjc", FS_INPUT])
        @Assert(succ)
        @Expect(freestandingArg(argList).isNone())
        @Expect(opts.ParseFromArgs(argList))
        @Expect(!opts.freestanding)
        @Expect(opts.implicitPrelude)
        @Expect(!opts.disableReflection)
    }

    @TestCase
    func FlagEnablesFreestandingNoPreludeAndDisablesReflection(): Unit {
        let (succ, argList) = freestandingParse(["cjc", "--freestanding", FS_INPUT])
        @Assert(succ)
        @Expect(freestandingArg(argList).isSome())
        let opts = GlobalOptions()
        @Assert(opts.ParseFromArgs(argList))
        @Expect(opts.freestanding)
        @Expect(!opts.implicitPrelude)
        @Expect(opts.disableReflection)
        @Expect(serializedContains(opts, "freestanding"))
    }

    @TestCase
    func AcceptedInFrontendMode(): Unit {
        let (succ, argList) = freestandingParse(["cjc-frontend", "--freestanding", FS_INPUT], frontendMode: true)
        @Assert(succ)
        @Expect(freestandingArg(argList).isSome())
        let opts = GlobalOptions()
        @Assert(opts.ParseFromArgs(argList))
        @Expect(opts.freestanding)
        @Expect(!opts.implicitPrelude)
        @Expect(opts.disableReflection)
    }

    @TestCase
    func CopyAndPostActionsPreserveInvariants(): Unit {
        let opts = GlobalOptions()
        opts.freestanding = true
        opts.implicitPrelude = true
        opts.disableReflection = false
        @Assert(opts.PerformPostActions())
        @Expect(opts.freestanding)
        @Expect(!opts.implicitPrelude)
        @Expect(opts.disableReflection)

        let copy = GlobalOptions(opts)
        @Expect(copy.freestanding)
        @Expect(!copy.implicitPrelude)
        @Expect(copy.disableReflection)
        @Expect(serializedContains(copy, "freestanding"))
    }

    @TestCase
    func IdOrdinalIsDistinct(): Unit {
        @Expect(IDIndex(ID.FREESTANDING), 195)
        @Expect(ID.FREESTANDING != ID.NO_PRELUDE)
        @Expect(ID.FREESTANDING != ID.DISABLE_REFLECTION)
    }

    @TestCase
    func BackendOptionsSelectsVanillaModuleDefaultPassPipelineWhenFreestanding(): Unit {
        let hosted = GlobalOptions()
        hosted.optimizationLevel = OptimizationLevel.O2
        @Expect(BackendOptions(hosted, "").passes, "default<O2>")

        let fs = GlobalOptions()
        fs.freestanding = true
        fs.optimizationLevel = OptimizationLevel.O2
        @Expect(BackendOptions(fs, "").passes, "module(default<O2>)")

        fs.optimizationLevel = OptimizationLevel.O0
        @Expect(BackendOptions(fs, "").passes, "module(default<O0>)")

        fs.target.arch = ArchType.WASM32
        fs.target.os = OSType.WASI
        fs.optimizationLevel = OptimizationLevel.O2
        @Expect(BackendOptions(fs, "").passes, "cj-wasm-lower-addrspace,module(default<O2>)")
    }
}
