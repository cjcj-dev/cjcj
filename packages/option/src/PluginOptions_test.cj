package cjcj::option

import std.unittest.*
import std.unittest.testmacro.*

@Test
class PluginOptionsTest {
    @TestCase
    func optionsAreScopedCopiedAndForwarded(): Unit {
        let args = ["cjc", "--plugin-option", "compose:generate=false", "--plugin-arg", "metrics:mode=count",
            "--plugin-option", "compose:generate=true", "--plugin-option", "compose:url=https://test/?x=1"]
        for (frontend in [false, true]) {
            let parsed = ArgList()
            @Assert(CreateOptionTable(frontendMode: frontend).ParseArgs(args, parsed))
            let opts = GlobalOptions()
            @Assert(opts.ParseFromArgs(parsed))
            let copy = GlobalOptions(opts)
            copy.pluginOptions["compose"]["generate"] = "changed"
            @Expect(opts.pluginOptions["compose"]["generate"], "true")
            @Expect(copy.pluginOptions["compose"]["url"], "https://test/?x=1")
            @Expect(copy.pluginOptions["metrics"]["mode"], "count")
        }
    }

    @TestCase
    func badOptionsDoNotMutateMap(): Unit {
        for (value in ["key=value", ":key=value", "id:=value", "id:key", "id:key=", "id:a:b=v", "a b:x=y"]) {
            let parsed = ArgList()
            @Assert(CreateOptionTable().ParseArgs(["cjc", "--plugin-option", value], parsed))
            let opts = GlobalOptions()
            @Expect(opts.ParseFromArgs(parsed), false)
            @Expect(opts.pluginOptions.isEmpty())
        }
    }
}
