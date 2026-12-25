package cjcj::compiler_unittest.resolver_tests

import cjcj::compiler_unittest.{CompileSource, FindTopLevelFunc, RequireFirstPackage}
import cjcj::frontend.CompileStage
import cjcj::option.ParseTargetTriple
import std.unittest.*
import std.unittest.testmacro.*

@Test
class WasmConditionsTest {
    @TestCase
    func SelectDeclarationsForHostProfile(): Unit {
        let source = """
            package profile
            @When[arch == "wasm32"] func archMatch() {}
            @When[os == "WASI"] func wasiOS() {}
            @When[os == "JS"] func jsOS() {}
            @When[wasm] func sharedCode() {}
            @When[wasm32_wasi] func wasiCode() {}
            @When[wasm32_wasip2] func p2Code() {}
            @When[wasm32_wasip3] func p3Code() {}
            @When[wasm32_js] func jsCode() {}
            @When[!wasm] func nativeCode() {}
            """
        for (target in ["wasm32-wasi", "wasm32-wasip2", "wasm32-wasip3", "wasm32-js",
            "x86_64-unknown-linux-gnu"]) {
            let result = CompileSource(source, stage: CompileStage.PARSE)
            @Assert(result.ok)
            let options = result.instance.invocation.globalOptions
            @Assert(ParseTargetTriple(options, target))
            options.checkUnexpectedCfgNames = true
            @Assert(result.instance.PerformConditionCompile())
            let pkg = RequireFirstPackage(result)
            for ((name, active) in [("archMatch", target.startsWith("wasm")), ("sharedCode", target.startsWith("wasm")),
                ("wasiOS", target.startsWith("wasm32-wasi")), ("wasiCode", target.startsWith("wasm32-wasi")),
                ("p2Code", target == "wasm32-wasip2"), ("p3Code", target == "wasm32-wasip3"),
                ("jsOS", target == "wasm32-js"), ("jsCode", target == "wasm32-js"),
                ("nativeCode", target.startsWith("x86"))]) {
                @Expect(FindTopLevelFunc(pkg, name).isSome(), active)
            }
            @Expect(result.diag.GetErrorCount(), 0u64)
            @Expect(result.diag.GetWarningCount(), 0u64)
        }
    }
}
