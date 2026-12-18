package cjcj::option

import std.unittest.*
import std.unittest.testmacro.*
import std.core.Option as CoreOption

private func timeTraceParse(args: Array<String>, frontendMode!: Bool = false): (Bool, ArgList) {
    let table = CreateOptionTable(frontendMode: frontendMode)
    let argList = ArgList()
    let succ = table.ParseArgs(args, argList)
    return (succ, argList)
}

private func timeTraceArg(argList: ArgList): CoreOption<OptionArgInstance> {
    for (arg in argList.args) {
        if (let Some(opt) <- (arg as OptionArgInstance)) {
            if (opt.info.GetID() == ID.TIME_TRACE) { return Some(opt) }
        }
    }
    return None
}

private let TT_INPUT = "packages/option/testdata/main.cj"

@Test
class TimeTraceOptionTest {
    @TestCase
    func BareFlagParsesWithEmptyValue(): Unit {
        let (succ, argList) = timeTraceParse(["cjc", "--time-trace", TT_INPUT])
        @Expect(succ)
        if (let Some(opt) <- timeTraceArg(argList)) {
            @Expect(opt.value, "")
        } else {
            @Expect(false, true)
        }
    }

    @TestCase
    func JoinedValueIsThePath(): Unit {
        let (succ, argList) = timeTraceParse(["cjc", "--time-trace=out/trace.json", TT_INPUT])
        @Expect(succ)
        if (let Some(opt) <- timeTraceArg(argList)) {
            @Expect(opt.value, "out/trace.json")
        } else {
            @Expect(false, true)
        }
    }

    @TestCase
    func AcceptedInFrontendMode(): Unit {
        let (succ, argList) = timeTraceParse(["cjc-frontend", "--time-trace=t.json", TT_INPUT], frontendMode: true)
        @Expect(succ)
        @Expect(timeTraceArg(argList).isSome())
    }

    @TestCase
    func DefaultsOffWhenAbsent(): Unit {
        let opts = GlobalOptions()
        @Expect(!opts.enableTimeTrace)
        @Expect(opts.timeTracePath, "")
        let (succ, argList) = timeTraceParse(["cjc", TT_INPUT])
        @Expect(succ)
        @Expect(timeTraceArg(argList).isNone())
    }

    @TestCase
    func BareFlagSetsDefaultPath(): Unit {
        let (succ, argList) = timeTraceParse(["cjc", "--time-trace", TT_INPUT])
        @Assert(succ)
        let opts = GlobalOptions()
        @Expect(opts.ParseFromArgs(argList))
        @Expect(opts.enableTimeTrace)
        @Expect(opts.timeTracePath, TIME_TRACE_DEFAULT_PATH)
    }

    @TestCase
    func ExplicitPathIsKept(): Unit {
        let (succ, argList) = timeTraceParse(["cjc", "--time-trace=build/cjc.trace.json", TT_INPUT])
        @Assert(succ)
        let opts = GlobalOptions()
        @Expect(opts.ParseFromArgs(argList))
        @Expect(opts.enableTimeTrace)
        @Expect(opts.timeTracePath, "build/cjc.trace.json")
    }

    @TestCase
    func EmptyJoinedValueFallsBackOrIsRejected(): Unit {
        let (succ, argList) = timeTraceParse(["cjc", "--time-trace=", TT_INPUT])
        if (succ) {
            let opts = GlobalOptions()
            if (opts.ParseFromArgs(argList)) {
                @Expect(opts.timeTracePath, TIME_TRACE_DEFAULT_PATH)
            }
        }
    }

    @TestCase
    func IdIsStable(): Unit {
        @Expect(ID.TIME_TRACE != ID.PROFILE_COMPILE_TIME)
    }
}
